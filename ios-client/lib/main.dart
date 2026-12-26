import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'sim_protocol.dart';

// Noir Graphite tokens — same values as SSmart POS GraphiteTheme.
const bg = Color(0xFF070708); // screenBase
const graphiteCard = Color(0xFF17171A), graphiteCardEnd = Color(0xFF101012);
const card = graphiteCard;
const platinum = Color(0xFFEDEDEA), ink = Color(0xFFF5F5F4);
const dim = Color(0xFF8E8E93), dim2 = Color(0xFF6E6E72);
const cardBorder = Color(0x14FFFFFF), cardBorderHi = Color(0x28FFFFFF);
const green = Color(0xFF3CDC78), red = Color(0xFFFF5A5A), teal = Color(0xFF2DD4BF);
// v1.6.0: version + public links (update checker reads the SideStore
// source; web client is the browser handset, same protocol v2).
const appVersion = '1.6.32';
const webClientUrl = 'https://saimsuhailqu.github.io/sim-relay-source/';
const sideStoreSourceUrl =
    'https://raw.githubusercontent.com/SaimSuhailQu/sim-relay-source/main/source.json';
// SSmart POS surface alphas: pattern-in-cards 0.42, modal 0.90,
// floating 0.50 + blur sigma 12, input/chip 0.65.
const patternCardAlpha = 0.42, modalAlpha = 0.90, floatingAlpha = 0.50;
LinearGradient cardGradient([double a = patternCardAlpha]) => LinearGradient(
    begin: Alignment.topCenter, end: Alignment.bottomCenter,
    colors: [graphiteCard.withOpacity(a), graphiteCardEnd.withOpacity(a)]);

/// ASCII waves background — same field/ink/chars as SSmart POS
/// AsciiBackgroundDesign.waves (ink 0x2EA0A0AF, chars ' .:-=+*#%@').
class AsciiWaves extends StatelessWidget {
  const AsciiWaves({super.key});
  @override
  Widget build(BuildContext context) => const RepaintBoundary(
      child: CustomPaint(painter: _WavesPainter(), size: Size.infinite));
}
class _WavesPainter extends CustomPainter {
  const _WavesPainter();
  @override
  void paint(Canvas canvas, Size size) {
    const chars = ' .:-=+*#%@';
    const fs = 11.0, cellW = 6.6, cellH = 12.65;
    final cols = (size.width / cellW).ceil(), rows = (size.height / cellH).ceil();
    final tp = TextPainter(textDirection: TextDirection.ltr);
    for (var r = 0; r < rows; r++) {
      final buf = StringBuffer();
      for (var c = 0; c < cols; c++) {
        final x = c / cols, y = r / rows;
        final wave = 0.5 + 0.5 * math.sin((x * 3 + y * 6) * math.pi + math.sin(x * 10) * 1.2);
        final idx = (wave * 0.55 * chars.length).floor().clamp(0, chars.length - 1);
        buf.write(chars[idx]);
      }
      tp.text = TextSpan(text: buf.toString(), style: const TextStyle(
          fontFamily: 'Menlo', fontSize: fs, height: 1.15, color: Color(0x2EA0A0AF)));
      tp.layout();
      tp.paint(canvas, Offset(0, r * cellH));
    }
  }
  @override
  bool shouldRepaint(covariant CustomPainter old) => false;
}

/// Translucent graphite card — ASCII pattern flows through (alpha 0.42).
class GlassCard extends StatelessWidget {
  final Widget child; final EdgeInsetsGeometry? margin;
  const GlassCard({super.key, required this.child, this.margin});
  @override
  Widget build(BuildContext context) => Container(
      margin: margin ?? const EdgeInsets.symmetric(horizontal: 16, vertical: 5),
      decoration: BoxDecoration(gradient: cardGradient(),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: cardBorder)),
      child: child);
}

/// Frosted floating surface: blur sigma 12 + floatingAlpha, like the
/// SSmart POS pill / floating bars.
class Frosted extends StatelessWidget {
  final Widget child;
  final BorderRadius borderRadius;
  const Frosted({super.key, required this.child,
      this.borderRadius = const BorderRadius.all(Radius.circular(14))});
  @override
  Widget build(BuildContext context) => RepaintBoundary(child: ClipRRect(
      borderRadius: borderRadius,
      child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 12, sigmaY: 12),
          child: Container(
              color: graphiteCard.withOpacity(floatingAlpha), child: child))));
}

/// Clearance reserved under page content for the floating status pill:
/// 48px pill + 10px top gap + 10px bottom gap. Content lives above
/// this strip in layout flow (like SSmart POS dock clearance), so the
/// pill can never cover the keypad, call buttons or a list's last row.
const double kPillClearance = 68.0;


void main() {
  // Crash guards: log framework/platform errors instead of dying silently.
  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    debugPrint('SIM Relay FlutterError: ${details.exception}');
  };
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const App());
}

class App extends StatelessWidget {
  const App({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData.dark().copyWith(scaffoldBackgroundColor: bg,
            colorScheme: const ColorScheme.dark(primary: platinum, surface: graphiteCard), textTheme: const TextTheme(bodyMedium: TextStyle(color: ink)), inputDecorationTheme: InputDecorationTheme(filled: true, fillColor: graphiteCard.withOpacity(0.65), hintStyle: const TextStyle(color: dim2), labelStyle: const TextStyle(color: dim), border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: cardBorder)), enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: cardBorder)), focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: cardBorderHi)))),
        home: const Home(),
      );
}

class Relay {
  // Deployed Cloudflare relay, prefilled so internet mode works out of
  // the box; still editable in Settings.
  static const defaultRelayUrl = 'wss://sim-relay.saimsuhailqu.workers.dev';
  WebSocketChannel? ch;
  bool connected = false, authed = false;
  String status = 'Not connected', sim = '';
  String activePath = ''; // 'Same Wi-Fi' | 'Internet relay' (auto mode)
  int battery = -1, signalLevel = -1;
  String carrier = '';
  bool charging = false;
  List<dynamic> blocked = <dynamic>[];
  int unreadSms = 0;
  String waitingNumber = '', waitingName = ''; // call waiting (2nd call)
  String missedNumber = '', missedName = ''; // missed-call call-back banner
  int? rttMs; // link latency from ping/pong
  DateTime? lastAudioFrame;
  int audioFrames = 0; // downlink frames received this call
  int audioTxFrames = 0; // uplink (mic) frames sent this call
  final List<int> _micCarry = []; // exact 640B mic framing carry
  int gwAudioSent = -1, gwAudioRecv = -1; // gateway counters from status
  int lastPlaybackPeak = 0, maxPlaybackPeak = 0;
  int micFramesSeen = 0, micPeak = 0;
  String voiceVerdict = ''; bool voiceDiagRunning = false;
  String doctorVerdict = ''; String gatewayDoctor = '';
  int gwAudioPeak = 0, gwAudioSilent = 0; bool gwAudioHeard = false;
  String gwAudioSource = '';
  String gwAudioMode = 'voicecall';
  DateTime? _lastMsgAt;
  Timer? _ringTimer;
  DateTime? _pingSent;
  Timer? _pingTimer, _authTimer, _retryTimer, _callWatchdog, _helloTimer;
  int _connGen = 0;
  String callState = 'idle', callNumber = '', callName = '';
  bool answering = false; // answer tapped, telecom ACTIVE not yet broadcast
  DateTime? callStartedAt; // set when call goes active, for pill duration
  String deviceId = '', deviceName = 'iPhone', callOwnerId = '', callOwnerName = '';
  // Protocol v2 encrypted session (v1.4.0).
  SimSession? _session;
  String _code = '', _secret = '';
  bool strongPairing = false; // QR secret in use (vs code-only)
  bool _terminalError = false; // revoked / old gateway: stop retry loop
  int _retryAttempt = 0;
  final List<Map<String, dynamic>> _sendQueue = [];
  // Gateway health checklist fields (from status).
  Map<String, dynamic> health = {};
  List<dynamic> auditLog = <dynamic>[], revoked = <dynamic>[];
  bool lockEnabled = true;
  double jitterMs = 0;
  // Voice-quality evidence (v1.6.28): Doctor previously passed broken
  // voice (only frames>0 + peak). Track arrival gaps + jitter-buffer
  // behaviour so choppy voice is a named culprit, not NO CULPRIT.
  int gapFrames = 0, maxGapMs = 0, concealFrames = 0, queueDrops = 0;
  final List<Uint8List> _playQueue = [];
  Timer? _playTimer; bool _playStarted = false; Uint8List? _lastReleased;
  int _concealRun = 0; DateTime? _primeSince;
  void resetVoiceStats() {
    gapFrames = 0; maxGapMs = 0; concealFrames = 0; queueDrops = 0;
    dupFramesDropped = 0; jitterMs = 0; _lastFrameAt = null;
    _playQueue.clear(); _playStarted = false; _concealRun = 0;
    _playTimer?.cancel(); _playTimer = null;
  }
  String gatewayDiagnostics = ''; // EMA of downlink frame gap deviation
  DateTime? _lastFrameAt;
  List<dynamic> devices = <dynamic>[];
  bool? defaultDialer;
  bool? callControlsLocked;
  // Privacy: only the owning handset plays/sends call audio. No
  // owner (answered on S8) = no audio here, never broadcast.
  bool get isCallOwner => callOwnerId.isNotEmpty && callOwnerId == deviceId;
  List<dynamic> contacts = <dynamic>[], callLog = <dynamic>[], sms = <dynamic>[];
  // v1.5.0 state
  bool muted = false, suppressedRing = false, silentNow = false;
  bool canSwapWaiting = false;
  String heldNumber = '', alertTitle = '', alertBody = '';
  Map<String, dynamic> rules = {};
  List<dynamic> shopQueue = <dynamic>[], scheduledSms = <dynamic>[];
  List<dynamic> recordings = <dynamic>[], simSlots = <dynamic>[];
  bool recordingEnabled = false, recordingNow = false;
  int selectedSubId = -1;
  bool otpAutoCopy = false; // set from prefs by Home
  // v1.6.0: active gateway (line) + ring style, set from prefs.
  String gatewayName = '';
  String get gwLabel => gatewayName.isEmpty ? 'gateway' : gatewayName;
  int gatewayCount = 0;
  String ringMode = 'sound_vibrate'; // sound_vibrate|vibrate|silent
  bool hapticsOn = true;
  Timer? _vibrateTimer;
  void Function(String otp)? onOtpAutoCopy;
  final Map<String, String> smsStatus = {};
  void Function() onChange = () {};
  static const audioChannel = MethodChannel('simrelay/audio');
  static const audioEvents = EventChannel('simrelay/audio_in');
  StreamSubscription? _audioSub;
  final _notif = FlutterLocalNotificationsPlugin();
  final List<String> log = <String>[];
  void diag(String m) {
    log.insert(0, '${DateTime.now().toIso8601String().substring(11, 19)} $m');
    if (log.length > 80) log.removeLast();
  }

  Future<void> initNotif() async {
    try {
      await _notif.initialize(const InitializationSettings(
          iOS: DarwinInitializationSettings()),
          onDidReceiveNotificationResponse: (resp) {
            // Missed-call notification tap = call back.
            final n = resp.payload ?? '';
            if (n.isNotEmpty) {
              diag('Call back from missed-call notification: $n');
              missedNumber = ''; missedName = '';
              send({'type': 'dial', 'number': n});
              onChange();
            }
          });
      await _notif.resolvePlatformSpecificImplementation<
          IOSFlutterLocalNotificationsPlugin>()?.requestPermissions(alert: true, badge: true, sound: true);
      diag('Notifications ready');
    } catch (e) {
      diag('Notifications unavailable: $e');
    }
  }

  Future<void> notify(String title, String body, {String? payload, bool ring = false}) async {
    try {
      await _notif.show(
          ring ? 424242 : DateTime.now().millisecondsSinceEpoch ~/ 1000, title, body,
          NotificationDetails(iOS: DarwinNotificationDetails(
              presentAlert: true,
              presentSound: !ring || ringMode == 'sound_vibrate',
              presentBadge: true,
              // Time-sensitive breaks through Focus for incoming calls.
              interruptionLevel: ring
                  ? InterruptionLevel.timeSensitive
                  : InterruptionLevel.active)),
          payload: payload);
    } catch (e) {
      diag('Notification failed: $e');
    }
  }
  /// Ring like a phone while backgrounded: repeat the alert sound every
  /// 4s until the call state leaves ringing.
  void _startRingAlerts() {
    _ringTimer?.cancel();
    _vibrateTimer?.cancel();
    final who = callName.isNotEmpty ? callName : callNumber;
    notify('Incoming call', who, ring: true);
    _ringTimer = Timer.periodic(const Duration(seconds: 4), (_) {
      if (callState != 'ringing') { _ringTimer?.cancel(); return; }
      notify('Incoming call', who, ring: true);
    });
    // Vibration is separate from the notification sound so
    // 'vibrate only' still buzzes and 'silent' stays truly silent.
    if (ringMode != 'silent') {
      HapticFeedback.vibrate();
      _vibrateTimer = Timer.periodic(const Duration(seconds: 2), (_) {
        if (callState != 'ringing') { _vibrateTimer?.cancel(); return; }
        HapticFeedback.vibrate();
      });
    }
  }
  void _stopRingAlerts() { _ringTimer?.cancel(); _vibrateTimer?.cancel(); }

  Future<void> connect() async {
   try {
    _terminalError = false; // manual connect always retries
    final p = await SharedPreferences.getInstance();
    // v1.6.0 multiple gateways: migrate legacy single-gateway prefs
    // into the gateway list once, then connect to the ACTIVE gateway
    // with its own pairing secret. Legacy keys stay in sync so a
    // downgrade still finds a pairing.
    var gateways = decodeGateways(p.getString('gateways'));
    if (gateways.isEmpty) {
      final mig = migrateLegacyGateway(
        code: p.getString('code') ?? '',
        host: p.getString('host') ?? '',
        relayUrl: p.getString('relayUrl') ?? defaultRelayUrl,
        mode: p.getString('mode') ?? 'auto',
        secret: p.getString('pairSecret') ?? '',
      );
      if (mig != null) {
        gateways = [mig];
        await p.setString('gateways', encodeGateways(gateways));
        await p.setString('activeGatewayId', mig.id);
        diag('Migrated existing pairing to gateway list (${mig.name})');
      }
    }
    final active = activeGateway(gateways, p.getString('activeGatewayId') ?? '');
    gatewayCount = gateways.length;
    gatewayName = active?.name ?? '';
    ringMode = p.getString('ringMode') ?? 'sound_vibrate';
    hapticsOn = p.getBool('haptics') ?? true;
    final code = (active?.code ?? p.getString('code') ?? '').trim().toUpperCase();
    _code = code;
    _secret = active?.secret ?? p.getString('pairSecret') ?? '';
    final host = (active?.host ?? p.getString('host') ?? '').trim();
    // Prefilled relay so internet/auto mode works out of the box.
    final relayUrl = (active != null && active.relayUrl.isNotEmpty
            ? active.relayUrl
            : p.getString('relayUrl') ?? defaultRelayUrl)
        .trim();
    final mode = active?.mode ?? p.getString('mode') ?? 'auto';
    deviceId = p.getString('deviceId') ?? '';
    if (deviceId.isEmpty) {
      final rnd = math.Random.secure();
      deviceId = 'dev-${DateTime.now().millisecondsSinceEpoch}-'
          '${List.generate(8, (_) => rnd.nextInt(16).toRadixString(16)).join()}';
      await p.setString('deviceId', deviceId);
    }
    deviceName = (p.getString('deviceName') ?? 'iPhone').trim();
    if (deviceName.isEmpty) deviceName = 'iPhone';
    if (code.isEmpty) { status = 'Enter pairing code in Settings'; onChange(); return; }
    if (p.getBool('keepalive') ?? true) {
      // Deferred + guarded: keepalive audio must never block/crash launch.
      Future<void>.delayed(const Duration(seconds: 2), startKeepalive);
    }
    // Auto mode: same Wi-Fi first (lowest latency), internet relay as
    // automatic fallback. The gateway listens on both at once.
    final paths = <String>[];
    if ((mode == 'local' || mode == 'auto') && host.isNotEmpty) paths.add('local');
    if ((mode == 'internet' || mode == 'auto') && relayUrl.isNotEmpty) paths.add('internet');
    if (paths.isEmpty) {
      status = mode == 'local'
          ? 'Enter $gwLabel local IP in Settings'
          : 'Enter relay URL in Settings';
      onChange(); return;
    }
    _retryTimer?.cancel();
    _attempt(paths, 0, code, host, relayUrl);
   } catch (e) {
    connected = false; authed = false;
    status = 'Connection setup failed — see Settings log';
    diag('Connect failed: $e');
    onChange();
   }
  }

  void _attempt(List<String> paths, int idx, String code, String host, String relayUrl) {
    final gen = ++_connGen;
    final path = paths[idx];
    final label = path == 'local' ? 'Same Wi-Fi' : 'Internet relay';
    final url = path == 'internet'
        ? '${normalizeRelayUrl(relayUrl)}/?room=$code&role=client&d=${Uri.encodeComponent(deviceId)}'
        : 'ws://$host:8765';
    try { ch?.sink.close(); } catch (_) {}
    connected = false; authed = false; activePath = ''; _session = null;
    // Mid-call reconnect: the SIM call continues on the S8; keep the
    // call screen and say so plainly instead of dropping to idle.
    status = callState == 'active'
        ? 'Reconnecting · $label… call continues on $gwLabel'
        : 'Connecting · $label…';
    onChange();
    diag('Connecting via $label: $url');
    WebSocketChannel channel;
    try {
      channel = WebSocketChannel.connect(Uri.parse(url));
    } catch (e) {
      _attemptFailed(paths, idx, code, host, relayUrl, gen);
      return;
    }
    ch = channel;
    _authTimer?.cancel();
    // Internet handshake gets longer (mobile data + gateway relay
    // reconnect window); local stays snappy for Auto fallback.
    // Internet gets 45s: gateway relay reconnect (incl. 30s
    // replaced-by-other-gateway wait) must not bounce us back to
    // local-first backoff while hello2 resends are still in flight.
    _authTimer = Timer(Duration(seconds: path == 'internet' ? 45 : 5), () {
      if (gen != _connGen || authed || _terminalError) return;
      diag('$label encrypted handshake did not complete in ${path == 'internet' ? 45 : 5}s');
      if (path == 'internet' && idx + 1 >= paths.length) {
        status = 'Gateway did not answer encrypted handshake — '
            'update the $gwLabel gateway app to v$appVersion (both sides must update)';
        onChange();
      }
      _attemptFailed(paths, idx, code, host, relayUrl, gen);
    });
    channel.stream.listen((data) {
      if (gen != _connGen) return;
      connected = true; _lastMsgAt = DateTime.now();
      if (data is List<int>) {
        // Encrypted audio frame; decrypt, ignore other devices' copies.
        final frame = _session?.decryptAudio(data);
        if (frame != null) _playAudio(frame);
        return;
      }
      _onText(data as String, code, path);
    }, onDone: () {
      if (gen != _connGen) return;
      _attemptFailed(paths, idx, code, host, relayUrl, gen);
    }, onError: (e) {
      if (gen != _connGen) return;
      _attemptFailed(paths, idx, code, host, relayUrl, gen);
    });
    if (path == 'internet') {
      // Handshake step 1 via relay (metadata only): our salt + device.
      // Gateway replies hello2_ack with its salt; then auth2 encrypted.
      // RESEND every 1.5s until ack: one hello2 sent while the gateway
      // relay socket was reconnecting used to be lost forever and the
      // internet path never came up.
      _clientSalt = SimSession.randomBytes(16);
      void sendHello() {
        if (gen != _connGen || authed || _session != null) return;
        try {
          channel.sink.add(jsonEncode({
            'type': 'hello2', 'v': 2, 'd': deviceId,
            'deviceName': deviceName,
            'clientSalt': base64Encode(_clientSalt!),
          }));
        } catch (_) {}
      }
      sendHello();
      _helloTimer?.cancel();
      _helloTimer = Timer.periodic(
          const Duration(milliseconds: 1500), (_) => sendHello());
    }
  }
  Uint8List? _clientSalt;
  String _gwSaltB64 = '';

  void _attemptFailed(List<String> paths, int idx, String code, String host,
      String relayUrl, int gen) {
    if (gen != _connGen || _terminalError) return;
    _authTimer?.cancel(); _helloTimer?.cancel();
    connected = false; authed = false; activePath = ''; _session = null;
    try { ch?.sink.close(); } catch (_) {}
    if (idx + 1 < paths.length) {
      status = 'Same Wi-Fi unreachable — trying Internet relay…';
      diag('Falling back to internet relay');
      onChange();
      _attempt(paths, idx + 1, code, host, relayUrl);
    } else {
      // Exponential backoff + jitter: 1s,2s,4s,...30s cap. Fast first
      // retries recover a mid-call drop; the cap stops battery burn.
      final delayMs = Backoff.delayMs(_retryAttempt++, math.Random().nextDouble());
      status = callState == 'active'
          ? 'Connection lost — call continues on $gwLabel, reconnecting in ${(delayMs / 1000).toStringAsFixed(0)}s'
          : 'Disconnected — reconnecting in ${(delayMs / 1000).toStringAsFixed(0)}s';
      diag('Reconnect backoff attempt $_retryAttempt: ${delayMs}ms');
      onChange();
      _retryTimer?.cancel();
      // Retry from the top so returning home switches back to Wi-Fi.
      _retryTimer = Timer(Duration(milliseconds: delayMs), () {
        if (!_terminalError) connect();
      });
    }
  }

  void _startPing() {
    _pingTimer?.cancel();
    _pingTimer = Timer.periodic(const Duration(seconds: 5), (_) async {
      if (!authed) return;
      // Dead-socket watchdog: nothing at all for 16s (3 pings) means iOS
      // or the network killed the connection silently — reconnect, the
      // gateway snapshot replays a still-ringing call on hello.
      final last = _lastMsgAt;
      if (last != null && DateTime.now().difference(last).inSeconds > 16) {
        diag('No gateway message for 16s — reconnecting');
        _lastMsgAt = DateTime.now();
        connect();
        return;
      }
      // Ping FIRST: awaiting prefs/keepalive before ping inflated RTT to seconds.
      if (_pingSent == null) {
        _pingSent = DateTime.now();
        send({'type': 'ping'});
        Timer(const Duration(seconds: 4), () => _pingSent = null);
      }
      // Keepalive health: if iOS stopped the silent engine, restart it
      // before the app gets suspended.
      try {
        final p = await SharedPreferences.getInstance();
        if ((p.getBool('keepalive') ?? true) && (callState == 'idle' || callState == 'ended')) { // never during dialing/ringing/active: keepalive fought call audio
          final st = await audioChannel.invokeMethod('keepalive_status');
          if ('$st'.contains('running=false')) {
            diag('Keepalive engine stopped ($st) — restarting');
            await startKeepalive();
          }
        }
      } catch (_) {}
    });
  }

  /// Plaintext wire entry: handshake + encrypted envelopes only.
  /// Everything else from the gateway arrives inside 'enc'.
  void _onText(String text, String code, String mode) {
    Map<String, dynamic> o;
    try {
      o = jsonDecode(text) as Map<String, dynamic>;
    } catch (e) {
      diag('Bad message from gateway: $e');
      return;
    }
    try {
      switch (o['type']) {
        case 'hello2': // local: gateway salt + nonce
          _beginAuth(o, mode);
          break;
        case 'hello2_ack': // internet: addressed to one device
          if ('${o['d']}' == deviceId) _beginAuth(o, mode);
          break;
        case 'enc':
          if ('${o['d']}' != deviceId) return; // another device's copy
          final plain = _session?.decryptText('${o['n']}', '${o['c']}');
          if (plain == null) {
            diag('Encrypted message failed verification — dropped');
            return;
          }
          _onInner(jsonDecode(plain) as Map<String, dynamic>, mode);
          break;
        case 'auth_challenge':
          // Old gateway (v1.3 plaintext). Fail plainly, never downgrade.
          _authTimer?.cancel(); _terminalError = true;
          status = 'Gateway app is an old version — update the S8 gateway '
              'to v$appVersion, then tap refresh (both sides must update)';
          diag('Old plaintext gateway refused — upgrade needed on $gwLabel');
          try { ch?.sink.close(); } catch (_) {}
          break;
        case 'error':
          // Plain errors are only for handshake failures (revoked,
          // rotated, upgrade) addressed to us or broadcast pre-auth.
          if (o['d'] != null && '${o['d']}' != deviceId) return;
          final message = '${o['message'] ?? ''}';
          if (!authed && _session != null &&
              message.contains('encrypted protocol')) {
            // Slow-handshake upgrade nudge meant for old clients; our
            // v2 handshake is already in flight.
            return;
          }
          if (message.contains('session restarted')) {
            diag('Gateway session restarted - reconnecting now');
            _session = null; authed = false; _gwSaltB64 = '';
            connect();
            return;
          }
          if (!authed && message.contains('Handshake expired')) {
            diag('Handshake expired - reconnecting hello2');
            _session = null; _gwSaltB64 = '';
            connect();
            return;
          }
          if (!authed && message.isNotEmpty) {
            _authTimer?.cancel();
            status = message;
            diag('Gateway: $message');
            if (message.contains('revoked') || message.contains('rotated')) {
              _terminalError = true;
              _retryTimer?.cancel();
            }
          } else if (message.isNotEmpty) {
            status = message; diag('Gateway error: $message');
          }
          break;
        default:
          // Plaintext control/SMS from an old gateway: never accept.
          diag('Ignored plaintext message from gateway: ${o['type']}');
      }
    } catch (e) {
      diag('Message handling error (ignored): $e');
    }
    onChange();
  }

  void _beginAuth(Map<String, dynamic> o, String mode) {
    // Duplicate ack (hello2 resend, SAME salt) must not reset the
    // session being handshaked. But an ack with a DIFFERENT salt is a
    // genuinely new gateway attempt (gateway relay reconnected): the
    // old session can never auth, so rebuild instead of ignoring it
    // until the timer (internet never came up, 2026-12-26).
    if (authed) return;
    if (_session != null && '${o['gwSalt']}' == _gwSaltB64) return;
    _gwSaltB64 = '${o['gwSalt']}';
    _helloTimer?.cancel();
    final gwSalt = base64Decode('${o['gwSalt']}');
    final nonce = '${o['nonce']}';
    _clientSalt ??= SimSession.randomBytes(16);
    final keys = deriveKeys(_code, _secret, gwSalt, _clientSalt!);
    _session = SimSession(deviceId, keys);
    // Step 2 (metadata): client salt, then encrypted auth2 proof.
    try {
      ch?.sink.add(jsonEncode({
        'type': 'auth2_hello', 'v': 2, 'd': deviceId,
        'deviceName': deviceName,
        'clientSalt': base64Encode(_clientSalt!),
      }));
    } catch (_) {}
    final token =
        sha256.convert(utf8.encode('$_code:$nonce')).toString();
    _sendRaw({
      'type': 'auth2', 'token': token,
      'deviceId': deviceId, 'deviceName': deviceName, 'proto': 2,
    });
    diag('Encrypted handshake sent via $mode '
        '(${_secret.isNotEmpty ? 'QR-secret' : 'code-only'} pairing)');
  }

  void _onInner(Map<String, dynamic> o, String mode) {
    switch (o['type']) {
      case 'auth_ok':
        authed = true;
        _retryAttempt = 0;
        strongPairing = o['strongPairing'] == true;
        activePath = mode == 'internet' ? 'Internet relay' : 'Same Wi-Fi';
        status = 'Connected · $activePath · encrypted';
        diag('Connected as $deviceName via $activePath (AES-GCM, '
            '${strongPairing ? 'QR-secret' : 'CODE-ONLY — scan QR for strong encryption'})');
        // Flush queued commands, refresh, resume mid-call audio.
        final queued = List.of(_sendQueue); _sendQueue.clear();
        for (final q in queued) { _sendRaw(q); }
        refreshAll(); _startPing();
        if ((callState == 'active' || callState == 'holding' || callState == 'dialing') && isCallOwner) {
          diag('Mid-call reconnect: resuming audio');
          startAudio();
        }
        break;
      case 'auth_fail':
        _authTimer?.cancel(); _terminalError = true; _retryTimer?.cancel();
        status = '${o['message'] ?? 'Pairing failed — check code / scan QR'}';
        break;
      case 'pong':
        if (_pingSent != null) {
          rttMs = DateTime.now().difference(_pingSent!).inMilliseconds;
          _pingSent = null;
        }
        break;
      case 'call_waiting':
        waitingNumber = '${o['number'] ?? ''}'; waitingName = '${o['name'] ?? ''}';
        canSwapWaiting = o['canSwap'] == true;
        diag('Call waiting: second call from ${waitingName.isNotEmpty ? waitingName : waitingNumber}');
        notify('Call waiting',
            'Second call: ${waitingName.isNotEmpty ? waitingName : waitingNumber}');
        break;
      case 'call_waiting_ended':
        waitingNumber = ''; waitingName = ''; break;
      case 'status':
        sim = '${o['sim'] ?? ''}';
        if (o.containsKey('defaultDialer')) {
          final dd = o['defaultDialer'] == true;
          if (dd != defaultDialer) {
            defaultDialer = dd;
            diag(dd ? 'Gateway is default phone app — answer/end enabled'
                    : 'Gateway is NOT default phone app — answer/end may fail; set it on $gwLabel');
          }
        }
        if (o.containsKey('callControlsLocked')) {
          final locked = o['callControlsLocked'] == true;
          if (locked != callControlsLocked) {
            callControlsLocked = locked;
            diag(locked
                ? '$gwLabel call controls LOCKED — nobody can answer/end from the gateway phone'
                : '$gwLabel call controls unlocked/off — Answer/End available on the gateway phone');
          }
        }
        if (o['devices'] is List) devices = o['devices'] as List;
        if (o['battery'] is num) battery = (o['battery'] as num).toInt();
        charging = o['charging'] == true;
        if (o['signalLevel'] is num) signalLevel = (o['signalLevel'] as num).toInt();
        if (o['carrier'] != null) carrier = '${o['carrier']}';
        if (o['blocked'] is List) blocked = o['blocked'] as List;
        if (o['audioSent'] is num) gwAudioSent = (o['audioSent'] as num).toInt();
        if (o['audioRecv'] is num) gwAudioRecv = (o['audioRecv'] as num).toInt();
        if (o['audioPeak'] is num) gwAudioPeak = (o['audioPeak'] as num).toInt();
        if (o['audioSilent'] is num) gwAudioSilent = (o['audioSilent'] as num).toInt();
        gwAudioHeard = o['audioHeard'] == true;
        if (o['audioSource'] != null) gwAudioSource = '${o['audioSource']}';
        if (o['audioMode'] != null) gwAudioMode = '${o['audioMode']}';
        health = o;
        if (o['audit'] is List) auditLog = o['audit'] as List;
        if (o['revoked'] is List) revoked = o['revoked'] as List;
        if (o.containsKey('lockEnabled')) lockEnabled = o['lockEnabled'] == true;
        if (o['rules'] is Map) rules = Map<String, dynamic>.from(o['rules'] as Map);
        silentNow = o['silentNow'] == true;
        if (o['shopQueue'] is List) shopQueue = o['shopQueue'] as List;
        if (o['scheduledSms'] is List) scheduledSms = o['scheduledSms'] as List;
        if (o['recordings'] is List) recordings = o['recordings'] as List;
        if (o['simSlots'] is List) simSlots = o['simSlots'] as List;
        recordingEnabled = o['recordingEnabled'] == true;
        recordingNow = o['recordingNow'] == true;
        if (o['selectedSubId'] is num) selectedSubId = (o['selectedSubId'] as num).toInt();
        if (o.containsKey('muted')) muted = o['muted'] == true;
        heldNumber = '${o['heldNumber'] ?? heldNumber}';
        // Reconcile: gateway says no live call but UI still shows one
        // (missed terminal broadcast) -> clear the stuck call screen.
        final gwState = '${o['callState'] ?? ''}';
        // Adopt a live call from status too: if the call_state ringing
        // broadcast was lost, the 5s status still makes the iPhone ring.
        if (['ringing', 'active', 'dialing', 'holding'].contains(gwState) &&
            (gwState == 'ringing' || isCallOwner) &&
            !['ringing', 'active', 'dialing', 'holding'].contains(callState)) {
          diag('Status adopt: gateway callState=$gwState, showing call screen');
          callState = gwState;
          callNumber = '${o['callNumber'] ?? ''}';
          callName = callNumber == 'TEST' ? 'Test ring' : callName;
          _armCallWatchdog();
          if (callState == 'ringing') _startRingAlerts();
          // Adopted active call must start audio too (was silent).
          if ((callState == 'active' || callState == 'holding' || callState == 'dialing') && isCallOwner) startAudio();
        }
        if (['idle', 'ended', 'missed'].contains(gwState) &&
            ['ringing', 'active', 'dialing', 'holding'].contains(callState)) {
          diag('Status reconcile: gateway callState=$gwState, clearing stuck $callState screen');
          callState = 'ended'; callStartedAt = null; callOwnerId = ''; callOwnerName = ''; answering = false; muted = false; _micCarry.clear(); resetVoiceStats(); stopAudio();
          _stopRingAlerts();
          _callWatchdog?.cancel();
        }
        break;
      case 'contacts': contacts = o['items'] ?? []; break;
      case 'call_log': callLog = o['items'] ?? []; break;
      case 'sms_list': sms = o['items'] ?? []; break;
      case 'sms_in':
        final isSpam = o['spam'] == true;
        if (!isSpam) unreadSms++;
        sms.insert(0, {'address': o['address'], 'body': o['body'], 'date': o['date'], 'kind': 1, 'threadHead': true, 'spam': isSpam});
        if (isSpam) {
          diag('SMS from ${o['address']} filed to Spam folder');
        } else {
          notify('SMS ${o['name']?.toString().isNotEmpty == true ? o['name'] : o['address']}', '${o['body']}');
          final otp = extractOtpCode('${o['body']}');
          if (otp != null && otpAutoCopy) {
            onOtpAutoCopy?.call(otp);
            diag('OTP auto-copied to clipboard');
          }
        }
        break;
      case 'mms_in':
        unreadSms++;
        sms.insert(0, {'address': o['address'], 'body': o['body'], 'date': o['date'],
            'kind': 1, 'threadHead': true, 'mms': true,
            'subject': o['subject'], 'image': o['image']});
        notify('MMS ${o['name']?.toString().isNotEmpty == true ? o['name'] : o['address']}',
            '${(o['subject'] ?? '').toString().isNotEmpty ? o['subject'] : o['body']}');
        diag('MMS received from ${o['address']}');
        break;
      case 'alert':
        alertTitle = '${o['title'] ?? 'Gateway alert'}';
        alertBody = '${o['body'] ?? ''}';
        notify(alertTitle, alertBody);
        diag('Gateway alert: $alertTitle — $alertBody');
        break;
      case 'rules':
        if (o['rules'] is Map) rules = Map<String, dynamic>.from(o['rules'] as Map);
        silentNow = o['silentNow'] == true;
        break;
      case 'shop_queue':
        if (o['items'] is List) shopQueue = o['items'] as List;
        break;
      case 'scheduled_list':
        if (o['items'] is List) scheduledSms = o['items'] as List;
        break;
      case 'mute_state':
        muted = o['muted'] == true;
        diag(muted ? 'Call muted' : 'Call unmuted');
        break;
      case 'held_ended':
        heldNumber = '';
        diag('Held call ended');
        break;
      case 'auto_reply':
        diag('Auto-reply SMS sent to ${o['number']} (${o['reason']})');
        break;
      case 'recording_saved':
        diag('Call recording saved on S8: ${o['name']} (${o['size']} bytes) — share from gateway screen');
        notify('Recording saved on gateway', '${o['name']}');
        break;
      case 'sms_status':
        smsStatus['${o['id']}'] = '${o['status']}'; break;
      case 'call_state':
        diag('Call state $callState -> ${o['state']} ${o['number'] ?? ''}${(o['reason'] ?? '').toString().isNotEmpty ? ' · ${o['reason']}' : ''}');
        callState = '${o['state']}';
        _armCallWatchdog();
        if (callState == 'active') callStartedAt ??= DateTime.now();
        if (callState == 'ended' || callState == 'missed' ||
            callState == 'idle') callStartedAt = null; callNumber = '${o['number'] ?? ''}'; callName = '${o['name'] ?? ''}';
        if (!(answering && '${o['state']}' == 'ringing' && '${o['ownerId'] ?? ''}'.isEmpty)) {
          callOwnerId = '${o['ownerId'] ?? ''}'; callOwnerName = '${o['ownerName'] ?? ''}';
        }
        if (o.containsKey('muted')) muted = o['muted'] == true;
        if (o.containsKey('heldNumber')) heldNumber = '${o['heldNumber'] ?? ''}';
        suppressedRing = o['suppressed'] == true;
        if (callState == 'ringing' && answering) {
          // Ringing re-broadcast while our answer is connecting: do NOT
          // wipe owner/answering/counters (v1.6.2) — that closed the
          // uplink/playback gates until ACTIVE and hid the evidence.
          diag('Ringing re-broadcast ignored while answering (owner kept)');
          callState = 'ringing';
        } else if (callState == 'ringing') {
          answering = false; _droppedAudioLogged = false;
          audioFrames = 0; audioTxFrames = 0; lastAudioFrame = null; resetVoiceStats();
          if (suppressedRing) {
            diag('Silent hours: ring suppressed (not VIP) — banner only');
          } else {
            _startRingAlerts();
          }
          // NO audio warm-up while ringing: starting the engine here
          // switched the microphone on before answer (and on every
          // paired iPhone). Mic starts only on answer/active owner.
        }
        if (callState != 'ringing') _stopRingAlerts();
        final wasAnswering = answering;
        if (callState == 'active') { answering = false; diag('Telecom ACTIVE received, owner=$callOwnerId me=$deviceId'); }
        // v1.6.3: engine started at answer tap kept ringing-era route/
        // format; rebuild once at ACTIVE for answered incoming calls.
        if ((callState == 'active' || callState == 'holding' || callState == 'dialing') && isCallOwner)
          startAudio(force: wasAnswering && callState == 'active');
        if (['active', 'dialing', 'holding'].contains(callState) &&
            callOwnerId.isNotEmpty && !isCallOwner) {
          callState = 'answered_elsewhere'; stopAudio(); answering = false;
          diag('Call is on the other paired phone (owner=$callOwnerName)');
        }
        if (callState == 'answered_elsewhere') stopAudio();
        if (callState == 'ended' || callState == 'missed' || callState == 'idle') {
          // Full terminal cleanup: owner/queue/audio from call 1 must
          // never block or replay into call 2.
          stopAudio(); answering = false; callOwnerId = ''; callOwnerName = '';
          waitingNumber = ''; waitingName = ''; muted = false; heldNumber = '';
          callStartedAt = null; _micCarry.clear(); resetVoiceStats();
          _sendQueue.removeWhere((q) => ['dial', 'answer', 'hangup', 'reject', 'dtmf'].contains(q['type']));
        }
        if (callState == 'missed') {
          missedNumber = callNumber; missedName = callName;
          if (!suppressedRing) {
            notify('Missed call — tap to call back',
                callName.isNotEmpty ? callName : callNumber, payload: callNumber);
          }
          send({'type': 'get_shop'}); // shop queue refresh
        }
        break;
      case 'diagnostics':
        diag('Gateway diagnostics received (Settings → Share)');
        gatewayDiagnostics = '${o['text'] ?? ''}';
        break;
      case 'doctor_report':
        gatewayDoctor = '${o['text'] ?? ''}';
        diag('Gateway Doctor received');
        doctorVerdict = doctorReport();
        break;
      case 'test_tone':
        diag('TEST TONE from gateway — loudspeaker test playback, route in next line');
        testToneUntil = DateTime.now().add(const Duration(seconds: 5));
        _startTestPlayback();
        break;
      case 'diag':
        diag('Gateway: ${o['message']}');
        break;
      case 'error':
        status = '${o['message']}'; diag('Gateway error: ${o['message']}'); break;
    }
    onChange();
  }

  /// Watchdog: call UI can never stick. Ringing/dialing time out,
  /// and after end/reject the screen clears even if the gateway's
  /// terminal broadcast is lost.
  void _armCallWatchdog() {
    _callWatchdog?.cancel();
    final secs = callState == 'ringing' ? 75
        : callState == 'dialing' ? 120 : 0;
    if (secs == 0) return;
    final armedFor = callState;
    _callWatchdog = Timer(Duration(seconds: secs), () {
      if (callState == armedFor) {
        diag('Watchdog: $armedFor timed out after ${secs}s, clearing call screen');
        callState = armedFor == 'ringing' ? 'missed' : 'ended';
        callStartedAt = null; callOwnerId = ''; callOwnerName = ''; answering = false; stopAudio(); onChange();
      }
    });
  }
  void _armEndWatchdog() {
    _callWatchdog?.cancel();
    _callWatchdog = Timer(const Duration(seconds: 6), () {
      if (['ringing', 'active', 'dialing', 'holding'].contains(callState)) {
        diag('Watchdog: no ended broadcast 6s after end tap, clearing call screen');
        callState = 'ended'; callStartedAt = null; callOwnerId = ''; callOwnerName = ''; answering = false; stopAudio(); onChange();
      }
    });
  }
  void send(Map<String, dynamic> o) {
    if (o['type'] == 'dial') {
      // Optimistic dialing screen; gateway broadcast confirms/clears.
      muted = false;
      callState = 'dialing'; callNumber = '${o['number'] ?? ''}';
      callName = ''; callOwnerId = deviceId; callOwnerName = deviceName;
      audioFrames = 0; audioTxFrames = 0; lastAudioFrame = null; resetVoiceStats();
      _micCarry.clear();
      _sendQueue.removeWhere((q) => ['dial', 'answer', 'hangup', 'reject', 'dtmf'].contains(q['type']));
      _armCallWatchdog(); onChange();
      // Start engine at dial: ringback/downlink plays in dialing and
      // mic uplink is ready the instant the far side answers.
      diag('Dial tapped — audio engine starting, owner claimed locally');
      startAudio();
    }
    if (o['type'] == 'answer') { _stopRingAlerts(); answering = true; callOwnerId = deviceId; callOwnerName = deviceName; _droppedAudioLogged = false; diag('Answer tapped at ${DateTime.now().toIso8601String()} — audio engine starting, owner claimed locally'); startAudio(); }
    if (o['type'] == 'hangup' || o['type'] == 'reject') _armEndWatchdog();
    if (o['type'] == 'set_mute') { muted = o['muted'] == true; onChange(); }
    o['deviceId'] = deviceId; o['deviceName'] = deviceName;
    if (['answer', 'reject', 'hangup', 'dial', 'dtmf'].contains(o['type'])) {
      diag('Sent ${o['type']}${o['number'] != null ? ' ${o['number']}' : ''}');
    }
    if (!authed || _session == null) {
      // Queue until the encrypted session is up (cap: never grow forever).
      if (_sendQueue.length < 20) _sendQueue.add(o);
      diag('Queued ${o['type']} until connected');
      return;
    }
    _sendRaw(o);
  }
  void _sendRaw(Map<String, dynamic> o) {
    try {
      final sess = _session;
      if (sess == null) return;
      ch?.sink.add(sess.encryptText(jsonEncode(o)));
    } catch (e) {
      diag('Send failed: $e');
    }
  }
  String plainSummary() {
    if (!connected) return 'Not connected to gateway. Next step: open SIM Relay GW on iPhone 7, tap Repair, check both phones on same Wi-Fi, then Paste & connect again.';
    if (callState == 'dialing' || callState == 'active') {
      if (audioFrames == 0) return 'Call connected but no voice arriving yet. Next step: wait 5 seconds; if still silent, send these diagnostics.';
      if (audioTxFrames == 0) return 'You can hear but your mic is not sending. Next step: allow microphone permission, then dial again.';
      return 'Call audio is moving both ways. If voice is silent, send these diagnostics - peak lines show the exact leg.';
    }
    return 'Connected and ready. Next step: dial a number, or call the iPhone 7 and answer here.';
  }
  /// Root-cause Doctor, same shape on XS, Android gateway and
  /// iPhone 7 gateway: every leg OK/BAD, culprits named with next
  /// step. One tap here also asks the gateway for its Doctor, so a
  /// single paste settles capture vs link vs XS playback.
  String doctorReport() {
    final inCall = callState == 'active' || callState == 'dialing';
    final culprits = <String>[];
    final lines = <String>[];
    void leg(bool ok, String name, String detail, [String fix = '']) {
      lines.add('${ok ? 'OK  ' : 'BAD '} [$name] $detail');
      if (!ok) culprits.add('$name: $fix');
    }
    leg(connected && authed, 'link', 'connected=$connected authed=$authed path=$activePath rtt=${rttMs ?? '-'}ms',
        'link down — audio tests mean nothing until connected; check gateway app + Wi-Fi/relay');
    leg(!inCall || isCallOwner, 'owner', 'state=$callState owner=$callOwnerName',
        'not call owner — downlink goes to the owning handset only; answer/dial from this phone');
    leg(!inCall || audioFrames > 0, 'downlink-frames', 'down=$audioFrames gatewaySent=$gwAudioSent',
        'no frames arriving — gateway capture or owner leg; read Gateway Doctor below');
    leg(!inCall || maxPlaybackPeak > 200, 'downlink-voice',
        'playbackPeak recent=$lastPlaybackPeak max=$maxPlaybackPeak gatewayPeak=$gwAudioPeak heard=$gwAudioHeard source=$gwAudioSource mode=$gwAudioMode',
        'frames arrive silent/weak — gateway tap/unit selection or XS session; check per-tap/unit peaks in Gateway Doctor');
    leg(!inCall || audioTxFrames > 0, 'uplink', 'up=$audioTxFrames gatewayRecv=$gwAudioRecv',
        'mic not sending — microphone permission / audio session leg on XS');
    final gapRate = audioFrames > 0 ? gapFrames * 100 ~/ audioFrames : 0;
    leg(!inCall || audioFrames < 100 || (jitterMs <= 35 && gapRate <= 8 && maxGapMs <= 400),
        'voice-quality',
        'jitter=${jitterMs.toStringAsFixed(0)}ms gaps>60ms=$gapFrames ($gapRate%) maxGap=${maxGapMs}ms concealed=$concealFrames queueDrops=$queueDrops dupDropped=$dupFramesDropped',
        'voice arriving broken/choppy — network jitter or gateway capture pacing; jitter buffer + concealment active, if still broken send this Doctor during the call');
    leg(activePath != 'Internet relay' || (connected && authed),
        'internet-relay',
        'path=${activePath.isEmpty ? 'none' : activePath} status=$status gatewayRelay=${health['relayConnected']} gatewayRelayError=${health['relayError'] ?? ''}',
        'internet path not authed - check gateway Doctor internet-relay leg (TLS CA / replaced by another gateway / gateway offline); same-Wi-Fi working does not prove internet');
    leg(health.isNotEmpty, 'gateway-health', 'gateway=${health['gwVersion'] ?? '?'} audioMode=${health['audioMode'] ?? '?'} shizuku=${health['shizukuStatus'] ?? ''}',
        'no gateway status yet — wait for connection, tap Doctor again');
    final verdict = culprits.isEmpty
        ? '--- NO CULPRIT in XS legs --- if still silent, read Gateway Doctor culprits below'
        : '--- CULPRITS FOUND (${culprits.length}) ---\n' +
            culprits.asMap().entries.map((e) => '${e.key + 1}. ${e.value}').join('\n');
    return '=== DOCTOR VERDICT (XS v$appVersion) ===\n' + lines.join('\n') + '\n' + verdict +
        (gatewayDoctor.isEmpty ? '\n\nGateway Doctor: requested — tap Doctor again in 2s to include it'
                               : '\n\n$gatewayDoctor');
  }
  String runDoctor() {
    send({'type': 'doctor'});
    send({'type': 'get_diagnostics'});
    doctorVerdict = doctorReport();
    diag(doctorVerdict);
    return doctorVerdict;
  }
  String diagnosticsExport() {
    final buf = StringBuffer()
      ..writeln('What this means: ${plainSummary()}')
      ..writeln()
      ..writeln('SIM Relay iPhone diagnostics v$appVersion')
      ..writeln('Status: $status')
      ..writeln('Gateway: $gatewayName ($gatewayCount stored)')
      ..writeln('Path: $activePath · RTT: ${rttMs ?? '-'}ms · jitter: ${jitterMs.toStringAsFixed(0)}ms')
      ..writeln('Encryption: AES-GCM protocol v2 · '
          '${strongPairing ? 'QR-secret pairing' : 'code-only pairing'}')
      ..writeln('Call: $callState $callNumber owner=$callOwnerName')
      ..writeln('Audio frames down=$audioFrames up=$audioTxFrames '
          'gateway sent=$gwAudioSent recv=$gwAudioRecv source=$gwAudioSource')
      ..writeln('Gateway health: ${jsonEncode(health)}')
      ..writeln(doctorVerdict.isEmpty ? 'Doctor: (not run - Settings > Call audio > Doctor)' : doctorVerdict)
      ..writeln('Voice verdict: ${voiceVerdict.isEmpty ? '(not run - Settings > Call audio > Voice diagnosis)' : voiceVerdict}')
      ..writeln()
      ..writeln('Audit log:')
      ..writeln(auditLog.isEmpty ? '(empty)' : auditLog.join('\n'))
      ..writeln()
      ..writeln('Client log:')
      ..writeln(log.join('\n'));
    if (gatewayDiagnostics.isNotEmpty) {
      buf..writeln()..writeln(gatewayDiagnostics);
    }
    return buf.toString();
  }
  Future<void> startKeepalive() async {
    try {
      final r = await audioChannel.invokeMethod('keepalive_start');
      diag('Background keepalive: $r');
    } catch (e) { diag('Keepalive failed: $e'); }
  }
  Future<void> stopKeepalive() async {
    try { await audioChannel.invokeMethod('keepalive_stop'); } catch (_) {}
  }
  /// v1.6.0: switch the active line. All per-gateway state is
  /// cleared first so contacts/SMS/call state from the old gateway
  /// can never bleed into the new one; then reconnect with the new
  /// gateway's own code/secret. One active line at a time.
  Future<void> switchGateway(String id) async {
    final p = await SharedPreferences.getInstance();
    final gateways = decodeGateways(p.getString('gateways'));
    final target = activeGateway(gateways, id);
    if (target == null || target.id != id) return;
    await p.setString('activeGatewayId', id);
    // Keep legacy keys mirroring the active gateway.
    await p.setString('code', target.code);
    await p.setString('host', target.host);
    await p.setString('relayUrl',
        target.relayUrl.isEmpty ? defaultRelayUrl : target.relayUrl);
    await p.setString('mode', target.mode);
    if (target.secret.isEmpty) {
      await p.remove('pairSecret');
    } else {
      await p.setString('pairSecret', target.secret);
    }
    _stopRingAlerts();
    stopAudio();
    contacts = []; callLog = []; sms = []; devices = []; blocked = [];
    auditLog = []; revoked = []; rules = {}; shopQueue = [];
    scheduledSms = []; recordings = []; simSlots = []; health = {};
    callState = 'idle'; callNumber = ''; callName = '';
    callOwnerId = ''; callOwnerName = ''; waitingNumber = '';
    waitingName = ''; missedNumber = ''; missedName = '';
    alertTitle = ''; alertBody = ''; heldNumber = '';
    unreadSms = 0; battery = -1; signalLevel = -1; rttMs = null;
    sim = ''; muted = false; answering = false; callStartedAt = null;
    _sendQueue.clear();
    diag('Switching line to ${target.name}');
    onChange();
    await connect();
  }

  Future<void> cycleGateway() async {
    final p = await SharedPreferences.getInstance();
    final gateways = decodeGateways(p.getString('gateways'));
    final next = nextGatewayId(gateways, p.getString('activeGatewayId') ?? '');
    if (next != (p.getString('activeGatewayId') ?? '')) {
      await switchGateway(next);
    }
  }

  void refreshAll() {
    send({'type': 'get_status'}); send({'type': 'get_contacts'});
    send({'type': 'get_call_log'}); send({'type': 'get_sms'});
    send({'type': 'get_rules'}); send({'type': 'get_shop'});
    send({'type': 'get_scheduled'}); send({'type': 'get_recordings'});
  }
  /// Merge + push smart rules to the gateway (enforced there).
  void updateRules(Map<String, dynamic> patch) {
    rules = {...rules, ...patch};
    send({'type': 'set_rules', 'rules': patch});
    onChange();
  }
  bool _audioReady = false;
  final List<Uint8List> _toneQueue = [];
  int _testGen = 0;
  /// Hear-tone tap: start XS playback LOCALLY first (loudspeaker engine
  /// ready + tone gate open), then ask the gateway. Previously XS only
  /// started playback when the gateway's test_tone message arrived, so
  /// a lost/delayed message on the iPhone 7 bridge meant frames were
  /// dropped by the idle gate and nothing was heard (Android worked
  /// because its broadcast landed first). 2026-12-24.
  Future<void> hearTone() async {
    diag('TEST hear tone tapped - starting XS playback, asking gateway');
    testToneUntil = DateTime.now().add(const Duration(seconds: 6));
    await _startTestPlayback();
    testToneUntil = DateTime.now().add(const Duration(seconds: 6));
    send({'type': 'test_tone'});
  }
  Future<void> _startTestPlayback() async {
    final gen = ++_testGen;
    // Idle test must be HEARD: loudspeaker + media mode, restore after.
    try { await audioChannel.invokeMethod('set_test_speaker', true); } catch (_) {}
    await startAudio();
    // Flush tone frames that arrived while the engine was starting
    // (down counted them, native dropped them = down=200 silent).
    final q = List<Uint8List>.from(_toneQueue); _toneQueue.clear();
    for (final f in q) _playAudio(f, fromQueue: true);
    if (q.isNotEmpty) diag('TEST TONE flushed ${q.length} queued frames');
    Future.delayed(const Duration(seconds: 7), () async {
      // Generation guard: a previous test's stop timer must never kill
      // the next test (hear then send within 5s = silent, device).
      if (gen != _testGen) return;
      if (testToneUntil != null && DateTime.now().isBefore(testToneUntil!)) return;
      if (callState != 'active' && callState != 'dialing' && !answering) {
        try { await audioChannel.invokeMethod('set_test_speaker', false); } catch (_) {}
        stopAudio();
      }
    });
  }
  Future<void> startAudio({bool force = false}) async {
    try {
      final r = await audioChannel.invokeMethod('start', force);
      _audioReady = true;
      diag('Call audio engine: $r');
    } catch (e) { diag('Call audio start failed: $e'); }
    _audioSub ??= audioEvents.receiveBroadcastStream().listen((data) {
      // Mic uplink only while the call is actually active and ours.
      if (data is Uint8List) {
        micFramesSeen++;
        final bd = ByteData.view(data.buffer, data.offsetInBytes, data.length);
        for (var i = 0; i + 1 < data.length; i += 2) {
          final v = bd.getInt16(i, Endian.little).abs();
          if (v > micPeak) micPeak = v;
        }
        if (audioTxFrames == 0 && micFramesSeen == 1) diag('First mic frame state=$callState owner=$isCallOwner muted=$muted');
      }
      if (data is Uint8List && isCallOwner && !muted &&
          callState != 'holding' && (callState == 'active' || callState == 'dialing' || answering)) {
        // Exact 640-byte framing: mic tap chunks are ~682B (1024@48k ->
        // 341 samples); sending them raw made the bridge keep only the
        // last 640B, chopping every chunk = periodic buzz. Accumulate
        // and emit only whole 20ms frames, carrying the remainder.
        _micCarry.addAll(data);
        while (_micCarry.length >= 640) {
          final frame = Uint8List.fromList(_micCarry.sublist(0, 640));
          _micCarry.removeRange(0, 640);
          audioTxFrames++;
          try {
            final sess = _session;
            if (sess != null && authed) ch?.sink.add(sess.encryptAudio(frame));
          } catch (_) {}
        }
      } else if (data is Uint8List) {
        _micCarry.clear();
      }
    });
  }
  Future<void> stopAudio() async { _audioReady = false; try { await audioChannel.invokeMethod('stop'); } catch (_) {} }

  /// Easy one-tap XS + gateway (iPhone 7 / S8) voice diagnosis:
  /// tone down, loopback up+down, mic capture, route - plain verdict.
  Future<String> runVoiceDiagnosis() async {
    if (voiceDiagRunning) return voiceVerdict;
    voiceDiagRunning = true; onChange();
    final lines = <String>['VOICE DIAGNOSIS v$appVersion'];
    try {
      lines.add('${authed ? '✓' : '✗'} Connection: ${authed ? 'connected ($activePath, gateway $gwLabel)' : 'NOT connected - pair/connect first'}');
      if (!authed) {
        lines.add('VERDICT: fix connection first, then run again.');
        voiceVerdict = lines.join('\n'); diag(voiceVerdict); return voiceVerdict;
      }
      // 1) Gateway -> XS tone (downlink + playback peak + route).
      var down0 = audioFrames; maxPlaybackPeak = 0;
      diag('VOICE DIAG 1/3 gateway tone...');
      await hearTone();
      await Future.delayed(const Duration(milliseconds: 3500));
      final toneDown = audioFrames - down0;
      final tonePeak = maxPlaybackPeak;
      lines.add('${toneDown > 20 && tonePeak > 100 ? '✓' : '✗'} Tone gateway→XS: down=$toneDown peak=$tonePeak ${toneDown == 0 ? '(no frames arrived)' : tonePeak <= 100 ? '(frames silent)' : '(heard? loudspeaker)'}');
      // 2) XS -> gateway -> XS loopback (uplink framing + bridge echo).
      down0 = audioFrames; maxPlaybackPeak = 0;
      diag('VOICE DIAG 2/3 loopback tone...');
      await sendTestToneLoopback();
      await Future.delayed(const Duration(milliseconds: 1800));
      final loopDown = audioFrames - down0;
      lines.add('${loopDown > 20 && maxPlaybackPeak > 100 ? '✓' : '✗'} Loopback XS→gateway→XS: down=$loopDown peak=$maxPlaybackPeak');
      // 3) XS mic capture (speak during this) + native route.
      final mic0 = micFramesSeen; micPeak = 0;
      diag('VOICE DIAG 3/3 mic - speak now...');
      await _startTestPlayback();
      await Future.delayed(const Duration(seconds: 3));
      final micDelta = micFramesSeen - mic0;
      String route = 'unknown';
      try { route = '${await audioChannel.invokeMethod('audio_status')}'; } catch (e) { route = 'audio_status failed: $e'; }
      lines.add('${micDelta > 5 && micPeak > 200 ? '✓' : '✗'} Mic XS: frames=$micDelta peak=$micPeak ${micDelta == 0 ? '(no mic frames - permission/engine)' : micPeak <= 200 ? '(mic silent - speak louder/closer)' : ''}');
      lines.add('Route XS: $route');
      send({'type': 'get_status'});
      await Future.delayed(const Duration(milliseconds: 700));
      lines.add('Counters: XS down=$audioFrames up=$audioTxFrames · gateway sent=$gwAudioSent recv=$gwAudioRecv peak=$gwAudioPeak heard=$gwAudioHeard source=$gwAudioSource · call=$callState owner=$isCallOwner');
      final toneOk = toneDown > 20 && tonePeak > 100;
      final loopOk = loopDown > 20;
      final micOk = micDelta > 5 && micPeak > 200;
      lines.add('VERDICT: ${!toneOk ? 'downlink/playback leg failing (gateway tone did not arrive loud on XS).' : !loopOk ? 'uplink/bridge echo leg failing (XS tone did not come back).' : !micOk ? 'XS mic leg failing.' : 'tone + loopback + mic all pass - if a real call is still silent/broken, fault is call capture/inject on gateway (use Diag ON + test call).'}');
    } catch (e) {
      lines.add('VERDICT: diagnosis error: $e');
    } finally {
      voiceDiagRunning = false;
      voiceVerdict = lines.join('\n');
      diag(voiceVerdict);
      onChange();
    }
    return voiceVerdict;
  }
  Future<void> sendTestToneLoopback() async {
    diag('TEST loopback: sending 2s tone, gateway echoes it back');
    testToneUntil = DateTime.now().add(const Duration(seconds: 6));
    await _startTestPlayback();
    testToneUntil = DateTime.now().add(const Duration(seconds: 6));
    send({'type': 'test_loopback'});
    final sess = _session;
    if (sess == null || !authed) { diag('TEST loopback: not connected'); return; }
    for (var n = 0; n < 100; n++) {
      final frame = Uint8List(640);
      final bd = ByteData.view(frame.buffer);
      for (var i = 0; i < 320; i++) {
        final v = (16000 * math.sin(2 * 3.141592653589793 * 880 * (n * 320 + i) / 16000)).round();
        bd.setInt16(i * 2, v, Endian.little);
      }
      try { ch?.sink.add(sess.encryptAudio(frame)); } catch (_) {}
      await Future.delayed(const Duration(milliseconds: 20));
    }
    diag('TEST loopback: tone sent');
  }
  bool _droppedAudioLogged = false;
  Uint8List? _lastPlayedFrame; DateTime? _lastPlayedAt; int dupFramesDropped = 0;
  DateTime? testToneUntil;
  void _startRelease() { _playStarted = true; }
  void _releaseFrame(Uint8List out, {bool conceal = false}) {
    if (!conceal) _lastReleased = out;
    audioChannel.invokeMethod('play', out).then((peak) { if (peak is num) { lastPlaybackPeak = peak.toInt(); if (lastPlaybackPeak > maxPlaybackPeak) maxPlaybackPeak = lastPlaybackPeak; } }).catchError((_) => null);
  }
  void _playAudio(Uint8List frame, {bool fromQueue = false}) {
    // Count reception BEFORE the play gate: ↓0 must mean no frames
    // arrived, not frames dropped by state/owner gating.
    if (audioFrames == 0) diag('First downlink audio frame received (state=$callState answering=$answering owner=$isCallOwner)');
    audioFrames++; lastAudioFrame = DateTime.now();
    // Duplicate/echo guard: exact same loud PCM frame again within
    // 300ms = duplicate delivery (local+relay) — drop it, voice was
    // doubled. Silence repeats legitimately, never dropped.
    {
      var pk = 0;
      for (var i = 0; i + 1 < frame.length; i += 2) {
        var v = frame[i] | (frame[i + 1] << 8); if (v > 32767) v -= 65536;
        if (v.abs() > pk) pk = v.abs();
      }
      final now = DateTime.now();
      if (pk > 500 && _lastPlayedFrame != null && _lastPlayedAt != null &&
          now.difference(_lastPlayedAt!).inMilliseconds < 300 &&
          _lastPlayedFrame!.length == frame.length) {
        var same = true;
        for (var i = 0; i < frame.length; i++) {
          if (_lastPlayedFrame![i] != frame[i]) { same = false; break; }
        }
        if (same) {
          dupFramesDropped++;
          if (dupFramesDropped % 50 == 1) diag('Duplicate downlink frame dropped total=$dupFramesDropped');
          return;
        }
      }
      if (pk > 500) { _lastPlayedFrame = Uint8List.fromList(frame); _lastPlayedAt = now; }
    }
    final prevFrame = _lastFrameAt;
    if (prevFrame != null) {
      final gap = DateTime.now().difference(prevFrame).inMilliseconds;
      if (gap > 60) gapFrames++;
      if (gap > maxGapMs) maxGapMs = gap;
      final dev = (gap - 20).abs().toDouble(); // 20ms frame cadence
      jitterMs = jitterMs == 0 ? dev : jitterMs * 0.9 + dev * 0.1;
    }
    _lastFrameAt = DateTime.now();
    // Only during an active call on the answering device. Idle frames
    // must never reach native play() (it used to auto-start the mic).
    final toneActive = testToneUntil != null && DateTime.now().isBefore(testToneUntil!);
    if (((callState != 'active' && callState != 'holding' && callState != 'dialing' && !answering) || !isCallOwner) && !toneActive) {
      if (!_droppedAudioLogged) {
        _droppedAudioLogged = true;
        diag('Audio frame received but not played: state=$callState owner=$isCallOwner');
      }
      return;
    }
    if (toneActive && !_audioReady && !fromQueue) {
      if (_toneQueue.length < 150) _toneQueue.add(frame);
      return;
    }
    var out = frame;
    if (toneActive && callState != 'active' && callState != 'dialing') {
      // Idle test gain: tone amplitude was 0.27FS at earpiece volume.
      out = Uint8List.fromList(frame);
      final bd = ByteData.view(out.buffer);
      for (var i = 0; i + 1 < out.length; i += 2) {
        var v = bd.getInt16(i, Endian.little) * 2;
        if (v > 30000) v = 30000; if (v < -30000) v = -30000;
        bd.setInt16(i, v, Endian.little);
      }
    }
    if (toneActive && callState != 'active' && callState != 'dialing') { _releaseFrame(out); return; }
    // Jitter buffer (v1.6.28): play-on-arrival turned bursty delivery
    // into broken/choppy voice. Hold 80ms, release steady 20ms/frame,
    // drop oldest past 300ms (live edge), conceal short gaps with an
    // attenuated repeat instead of a silence chop. Never stop player.
    _playQueue.add(out);
    while (_playQueue.length > 15) { _playQueue.removeAt(0); queueDrops++; }
    if (!_playStarted && _playQueue.length >= 4) _startRelease();
    _playTimer ??= Timer.periodic(const Duration(milliseconds: 20), (_) {
      if (_playQueue.isNotEmpty) {
        if (!_playStarted && _playQueue.length < 4) {
          // Sparse frames must still play: prime max 120ms, never mute.
          _primeSince ??= DateTime.now();
          if (DateTime.now().difference(_primeSince!).inMilliseconds < 120) return;
        }
        _primeSince = null;
        _playStarted = true; _concealRun = 0;
        _releaseFrame(_playQueue.removeAt(0));
      } else if (callState != 'active' && callState != 'dialing' && callState != 'holding') {
        _playTimer?.cancel(); _playTimer = null; _playStarted = false;
      } else if (_playStarted && _lastReleased != null && _concealRun < 3 &&
          (callState == 'active' || callState == 'dialing')) {
        _concealRun++; concealFrames++;
        final c = Uint8List.fromList(_lastReleased!);
        final bd = ByteData.view(c.buffer);
        for (var i = 0; i + 1 < c.length; i += 2) {
          bd.setInt16(i, bd.getInt16(i, Endian.little) ~/ 2, Endian.little);
        }
        _releaseFrame(c, conceal: true);
      }
    });
  }
}

class Home extends StatefulWidget {
  const Home({super.key});
  @override State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> with WidgetsBindingObserver {
  final relay = Relay();
  int tab = 2; // Keypad (Recents, Contacts, Keypad, Messages, Settings)
  int settingsPage = 0; // Home/Relay/SIMs/Logs/More pages
  String dial = '', search = '', smsSearch = '', recentsSearch = '';
  bool showSpam = false;
  // v1.5.0 local state (persisted): speed dial digit->'name|number',
  // call notes key->note, SMS templates, OTP auto-copy.
  Map<String, String> speedDial = {};
  Map<String, String> callNotes = {};
  List<String> templates = [
    'Assalam-o-Alaikum, I will call you back shortly.',
    'Shop is open, please come.',
    'Your order is ready.',
    'Please call me when free.',
  ];
  bool otpAutoCopy = false;
  // v1.6.0 polish state: onboarding wizard, biometric Settings lock,
  // ring style + haptics, update checker.
  bool showOnboarding = false;
  int onboardPage = 0;
  bool biometricLock = false;
  bool settingsUnlocked = false;
  bool _authPrompted = false;
  String ringMode = 'sound_vibrate';
  bool hapticsOn = true;
  String updateStatus = '';
  bool checkingUpdate = false;
  final _autoReplyCtrl = TextEditingController();
  final _vipCtrl = TextEditingController();
  final _spamCtrl = TextEditingController();
  bool _rulesFilled = false;
  String _fmtMin(int m) =>
      '${(m ~/ 60).toString().padLeft(2, '0')}:${(m % 60).toString().padLeft(2, '0')}';
  Future<void> _saveLocal() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('speedDial', jsonEncode(speedDial));
    await p.setString('callNotes', jsonEncode(callNotes));
    await p.setStringList('templates', templates);
    await p.setBool('otpAutoCopy', otpAutoCopy);
  }
  Widget avatar(String name, String number, {double radius = 20, String? photo}) {
    if (photo != null && photo.isNotEmpty) {
      try {
        return CircleAvatar(radius: radius,
            backgroundImage: MemoryImage(base64Decode(photo)));
      } catch (_) {}
    }
    return CircleAvatar(radius: radius,
        backgroundColor: const Color(0x14EDEDEA),
        child: Text(initialsOf(name, number),
            style: const TextStyle(color: platinum,
                fontWeight: FontWeight.w700)));
  }
  // Call audio route: earpiece by default (v1.6.2 fix — was hardcoded
  // speaker=true, so every call was on loudspeaker). Persisted as
  // 'speakerDefault'; Settings toggle and in-call toggle share it.
  bool speaker = false;
  Future<void> _setSpeaker(bool v, {bool persist = false}) async {
    if (mounted) setState(() => speaker = v);
    // In-call toggle is session-only: earpiece is the default every call
    // (voice was speaker-only because one tap persisted forever).
    // Only the Settings toggle persists the default.
    if (persist) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('speakerDefault', v);
    }
    try {
      await Relay.audioChannel.invokeMethod('set_speaker', v);
    } catch (_) {}
  }
  bool callMinimized = false; // call screen tucked away, pill shows call
  bool showDtmf = false; // in-call keypad only when explicitly opened
  Timer? _tick;
  List<String> favourites = <String>[]; // 'name|number', persisted
  bool isFavourite(String number) =>
      favourites.any((f) => f.split('|').last == number);
  Future<void> toggleFavourite(String name, String number) async {
    setState(() {
      if (isFavourite(number)) {
        favourites.removeWhere((f) => f.split('|').last == number);
      } else {
        favourites.add('$name|$number');
      }
    });
    final p = await SharedPreferences.getInstance();
    await p.setStringList('favourites', favourites);
  }
  @override
  void initState() {
    super.initState();
    relay.onChange = () {
      if (!_rulesFilled && relay.rules.isNotEmpty) {
        _rulesFilled = true;
        _autoReplyCtrl.text = '${relay.rules['autoReplyText'] ?? ''}';
        _vipCtrl.text =
            ((relay.rules['vip'] as List?) ?? []).join(', ');
        _spamCtrl.text =
            ((relay.rules['spamKeywords'] as List?) ?? []).join(', ');
      }
      if (!['ringing', 'active', 'dialing', 'holding'].contains(relay.callState)) {
        callMinimized = false;
        showDtmf = false;
      }
      if (mounted) setState(() {});
    };
    // 1s tick so the floating pill call duration stays live.
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && (relay.callState == 'active' || relay.callState == 'holding')) setState(() {});
    });
    relay.diag('App started');
    WidgetsBinding.instance.addObserver(this);
    SharedPreferences.getInstance().then((p) {
      if (!mounted) return;
      setState(() {
        favourites = p.getStringList('favourites') ?? <String>[];
        try {
          speedDial = Map<String, String>.from(
              jsonDecode(p.getString('speedDial') ?? '{}') as Map);
        } catch (_) {}
        try {
          callNotes = Map<String, String>.from(
              jsonDecode(p.getString('callNotes') ?? '{}') as Map);
        } catch (_) {}
        templates = p.getStringList('templates') ?? templates;
        otpAutoCopy = p.getBool('otpAutoCopy') ?? false;
        relay.otpAutoCopy = otpAutoCopy;
        showOnboarding = !(p.getBool('onboarded') ?? false);
        biometricLock = p.getBool('biometricSettings') ?? false;
        ringMode = p.getString('ringMode') ?? 'sound_vibrate';
        hapticsOn = p.getBool('haptics') ?? true;
        relay.ringMode = ringMode;
        relay.hapticsOn = hapticsOn;
        speaker = p.getBool('speakerDefault') ?? false;
      });
      // Tell native the desired route now, so it is applied at call
      // start even if the user never touches the in-call toggle.
      Relay.audioChannel.invokeMethod('set_speaker', speaker)
          .catchError((_) => null);
    });
    relay.onOtpAutoCopy = (otp) {
      Clipboard.setData(ClipboardData(text: otp));
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('OTP $otp auto-copied')));
      }
    };
    WidgetsBinding.instance.addPostFrameCallback((_) {
      relay.connect();
      Future<void>.delayed(const Duration(seconds: 1), relay.initNotif);
    });
  }
  @override
  void dispose() { _tick?.cancel(); WidgetsBinding.instance.removeObserver(this); super.dispose(); }
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      // Make sure background survival is armed before iOS suspends us.
      relay.startKeepalive();
    }
    if (state == AppLifecycleState.resumed) {
      if (!relay.connected || !relay.authed) {
        relay.connect(); // snapshot replays a still-ringing call
      } else {
        relay.send({'type': 'get_status'});
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final inCall = ['ringing', 'active', 'dialing', 'holding'].contains(relay.callState);
    // Full call screen replaces everything: no pill, no tab dock.
    // The pill appears only when the call is minimised.
    final showCallScreen =
        inCall && (!callMinimized || relay.callState == 'ringing');
    return Scaffold(
      backgroundColor: bg,
      body: Stack(children: [
        const Positioned.fill(child: AsciiWaves()),
        SafeArea(child: Column(children: [
          Padding(padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Row(children: [
              const Text('SIM Relay', style: TextStyle(color: ink, fontSize: 20,
                  fontWeight: FontWeight.w700, letterSpacing: -0.4)),
              const Spacer(),
              IconButton(icon: const Icon(Icons.refresh, color: dim),
                  tooltip: 'Reconnect to gateway',
                  onPressed: () { relay.connect(); }),
            ])),
          if (relay.missedNumber.isNotEmpty && !inCall)
            Padding(padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: GlassCard(margin: EdgeInsets.zero,
                child: ListTile(dense: true,
                  leading: const Icon(Icons.call_missed, color: red),
                  title: Text('Missed call: ${relay.missedName.isNotEmpty ? relay.missedName : relay.missedNumber}',
                      style: const TextStyle(color: ink, fontWeight: FontWeight.w600)),
                  trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                    TextButton(onPressed: () {
                      final n = relay.missedNumber;
                      relay.missedNumber = ''; relay.missedName = '';
                      relay.send({'type': 'dial', 'number': n});
                      setState(() {});
                    }, child: const Text('Call back', style: TextStyle(color: green))),
                    IconButton(icon: const Icon(Icons.close, color: dim, size: 18),
                        onPressed: () => setState(() {
                          relay.missedNumber = ''; relay.missedName = '';
                        })),
                  ])))),
          if (relay.alertTitle.isNotEmpty)
            Padding(padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: GlassCard(margin: EdgeInsets.zero,
                child: ListTile(dense: true,
                  leading: const Icon(Icons.warning_amber, color: red),
                  title: Text(relay.alertTitle,
                      style: const TextStyle(color: ink, fontWeight: FontWeight.w600)),
                  subtitle: Text(relay.alertBody, style: const TextStyle(color: dim)),
                  trailing: IconButton(icon: const Icon(Icons.close, color: dim, size: 18),
                      onPressed: () => setState(() {
                        relay.alertTitle = ''; relay.alertBody = '';
                      }))))),
          if (relay.silentNow && !inCall)
            const Padding(padding: EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: GlassCard(margin: EdgeInsets.zero,
                child: ListTile(dense: true,
                  leading: Icon(Icons.nightlight_round, color: teal),
                  title: Text('Silent hours active — only VIP numbers ring',
                      style: TextStyle(color: ink, fontWeight: FontWeight.w600))))),
          if (relay.waitingNumber.isNotEmpty)
            Padding(padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: GlassCard(margin: EdgeInsets.zero,
                child: ListTile(dense: true,
                  leading: const Icon(Icons.call, color: teal),
                  title: Text('Call waiting: ${relay.waitingName.isNotEmpty ? relay.waitingName : relay.waitingNumber}',
                      style: const TextStyle(color: ink, fontWeight: FontWeight.w600)),
                  subtitle: Text(relay.canSwapWaiting
                      ? 'Swap holds the current call'
                      : 'Swap unavailable (call cannot hold) — reject second',
                      style: const TextStyle(color: dim)),
                  trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                    if (relay.canSwapWaiting)
                      TextButton(onPressed: () =>
                          relay.send({'type': 'swap_call'}),
                          child: const Text('Swap', style: TextStyle(color: green))),
                    TextButton(onPressed: () =>
                        relay.send({'type': 'reject_waiting'}),
                        child: const Text('Reject', style: TextStyle(color: red))),
                  ])))),
          if (relay.callState == 'answered_elsewhere')
            Padding(padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: GlassCard(margin: EdgeInsets.zero,
                child: Padding(padding: const EdgeInsets.all(12),
                  child: Text('Call answered on ${relay.callOwnerName.isEmpty ? 'another device' : relay.callOwnerName}',
                      style: const TextStyle(color: teal))))),
          Expanded(child: switch (tab) {
            0 => recents(),
            1 => contactsTab(),
            2 => dialer(),
            3 => messages(),
            _ => settingsGate(),
          }),
          // Reserved strip: content ends here, pill floats over the
          // waves in this space — nothing tappable hides behind it.
          const SizedBox(height: kPillClearance),
        ])),
        if (!showCallScreen) floatingPill(inCall),
        if (showCallScreen) callOverlay(),
        if (showOnboarding && !showCallScreen) onboardingOverlay(),
      ]),
      // Floating pill dock, SSmart POS geometry: transparent outer,
      // 16pt side margins, 10 top / 14 bottom, capsule radius 999,
      // frosted blur sigma 12 at floatingAlpha 0.50, hairline
      // cardBorderHi, always visible, no collapse. In layout flow as
      // bottomNavigationBar so content can never hide behind it.
      // iOS Phone tab order, Messages in place of Voicemail, Settings last.
      bottomNavigationBar: showCallScreen ? null : SafeArea(top: false, bottom: false,
        child: Padding(padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
          child: Frosted(borderRadius: BorderRadius.circular(999),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
              decoration: BoxDecoration(
                  color: graphiteCard.withOpacity(floatingAlpha),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: cardBorderHi)),
              child: Row(children: [
                _tabItem(0, Icons.schedule, 'Recents'),
                _tabItem(1, Icons.person_outline, 'Contacts'),
                _tabItem(2, Icons.dialpad, 'Keypad'),
                _tabItem(3, Icons.chat_bubble_outline, 'Messages',
                    badge: relay.unreadSms),
                _tabItem(4, Icons.settings_outlined, 'Settings'),
              ]))))),
    );
  }

  Widget _tabItem(int i, IconData icon, String label, {int badge = 0}) {
    final sel = tab == i;
    return Expanded(child: Semantics(
        button: true, selected: sel, label: label,
        child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: () => setState(() {
          if (hapticsOn) HapticFeedback.selectionClick();
          if (tab == 4 && i != 4) {
            // Leaving Settings re-locks it (biometric gate).
            settingsUnlocked = false;
            _authPrompted = false;
          }
          tab = i;
          if (i == 3) relay.unreadSms = 0; // opening Messages clears badge
        }),
      child: Container(height: 48, alignment: Alignment.center,
        decoration: BoxDecoration(
            color: sel ? platinum.withOpacity(0.20) : Colors.transparent,
            borderRadius: BorderRadius.circular(999)),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Stack(clipBehavior: Clip.none, children: [
            Icon(icon, size: 25, color: sel ? platinum : dim2),
            if (badge > 0)
              Positioned(right: -8, top: -5, child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(color: red,
                    borderRadius: BorderRadius.circular(9)),
                child: Text('$badge', style: const TextStyle(color: Colors.white,
                    fontSize: 10, fontWeight: FontWeight.w800)))),
          ]),
          const SizedBox(height: 2),
          Text(label, style: TextStyle(fontSize: 9,
              color: sel ? platinum : dim2,
              fontWeight: sel ? FontWeight.w700 : FontWeight.w500)),
        ])))));
  }

  String _callDuration() {
    final t = relay.callStartedAt;
    if (t == null) return '';
    final d = DateTime.now().difference(t);
    final m = d.inMinutes.toString().padLeft(2, '0');
    final sec = (d.inSeconds % 60).toString().padLeft(2, '0');
    return d.inHours > 0 ? '${d.inHours}:$m:$sec' : '$m:$sec';
  }

  /// Floating status pill, SSmart POS style: capsule radius 999,
  /// frosted blur sigma 12, floatingAlpha 0.50 graphite, hairline
  /// cardBorderHi, 16pt side margins, always visible, no collapse.
  /// Idle: connection state/path + S8 battery, tap opens Settings
  /// (status/health). In call (screen minimised): caller + live
  /// duration, tap returns to the call screen. It floats in the
  /// reserved clearance strip above the tab dock, so it never
  /// covers the keypad or call buttons.
  Widget floatingPill(bool inCall) {
    final who = relay.callName.isNotEmpty ? relay.callName : relay.callNumber;
    final String text;
    final IconData icon;
    final Color dot;
    if (inCall) {
      final dur = _callDuration();
      text = relay.callState == 'ringing'
          ? 'Incoming · $who'
          : relay.callState == 'holding'
              ? '$who · on hold${dur.isNotEmpty ? ' · $dur' : ''} · tap to return'
              : '$who${relay.muted ? ' · muted' : ''}${dur.isNotEmpty ? ' · $dur' : ''} · tap to return';
      icon = Icons.call;
      dot = green;
    } else if (relay.authed) {
      text = '${relay.gatewayCount > 1 && relay.gatewayName.isNotEmpty ? '${relay.gatewayName} · ' : ''}${relay.activePath}'
          '${relay.battery >= 0 ? ' · ${relay.gwLabel} ${relay.battery}%${relay.charging ? ' charging' : ''}' : ''}'
          '${relay.signalLevel >= 0 ? ' · signal ${relay.signalLevel}/4' : ''}${relay.carrier.isNotEmpty ? ' · ${relay.carrier}' : ''}'
          '${relay.rttMs != null ? ' · ${relay.rttMs} ms' : ''}';
      icon = relay.activePath == 'Internet relay' ? Icons.cloud_outlined : Icons.wifi;
      dot = green;
    } else {
      text = relay.status;
      icon = Icons.link_off;
      dot = red;
    }
    return Positioned(left: 16, right: 16, bottom: 10,
      child: Frosted(borderRadius: BorderRadius.circular(999),
        child: Material(color: Colors.transparent,
          child: InkWell(borderRadius: BorderRadius.circular(999),
            onTap: () => setState(() {
              if (inCall) { callMinimized = false; } else { tab = 4; }
            }),
            child: Container(height: 48,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              decoration: BoxDecoration(
                  color: graphiteCard.withOpacity(floatingAlpha),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: inCall ? green.withOpacity(0.55) : cardBorderHi)),
              child: Row(children: [
                Icon(Icons.circle, size: 9, color: dot),
                const SizedBox(width: 9),
                Icon(icon, size: 17, color: inCall ? green : platinum),
                const SizedBox(width: 8),
                Expanded(child: Text(text,
                    style: TextStyle(color: ink, fontSize: 13,
                        fontWeight: inCall ? FontWeight.w700 : FontWeight.w600),
                    overflow: TextOverflow.ellipsis)),
                if (!inCall && relay.gatewayCount > 1)
                  IconButton(
                    icon: const Icon(Icons.swap_horiz, size: 19, color: teal),
                    tooltip: 'Switch line (${relay.gatewayName})',
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                    onPressed: () async {
                      if (hapticsOn) HapticFeedback.lightImpact();
                      await relay.cycleGateway();
                      if (mounted) setState(() {});
                    }),
                Icon(inCall ? Icons.keyboard_arrow_up : Icons.chevron_right,
                    size: 18, color: dim),
              ]))))));
  }

  /// Clean full-screen call surface: opaque Noir Graphite base with
  /// ASCII waves over it — nothing behind (keypad, pill, dock) can
  /// show through. Name/number shown once; DTMF keypad only when
  /// explicitly opened during an active call.
  Widget callOverlay() => Positioned.fill(child: Stack(children: [
        const Positioned.fill(child: ColoredBox(color: bg)),
        const Positioned.fill(child: AsciiWaves()),
        SafeArea(child: Stack(children: [
            if (relay.callState != 'ringing')
              Positioned(top: 4, right: 12, child: IconButton(
                tooltip: 'Minimise — call stays in the floating pill',
                icon: const Icon(Icons.keyboard_arrow_down, color: platinum, size: 30),
                onPressed: () => setState(() => callMinimized = true))),
            Positioned.fill(child: Column(
                mainAxisAlignment: MainAxisAlignment.center, children: [
            Text(relay.callState == 'ringing'
                    ? (relay.suppressedRing ? 'Incoming call · silent hours' : 'Incoming call')
                    : relay.callState == 'dialing' ? 'Dialing…'
                    : relay.callState == 'holding'
                        ? 'On hold${_callDuration().isNotEmpty ? ' · ${_callDuration()}' : ''}'
                        : _callDuration().isNotEmpty
                            ? 'In call · ${_callDuration()}${relay.muted ? ' · muted' : ''}'
                            : 'In call',
                style: const TextStyle(color: dim, fontSize: 16)),
            const SizedBox(height: 14),
            avatar(relay.callName, relay.callNumber, radius: 36),
            const SizedBox(height: 12),
            // Name/number once: name large + number under it, or the
            // number alone large when there is no name.
            Text(relay.callName.isNotEmpty ? relay.callName : relay.callNumber,
                textAlign: TextAlign.center,
                style: const TextStyle(color: ink, fontSize: 36, fontWeight: FontWeight.w700)),
            if (relay.callName.isNotEmpty)
              Text(relay.callNumber, style: const TextStyle(color: dim, fontSize: 18)),
            const SizedBox(height: 10),
            // Link quality: path + ping latency + whether audio is flowing.
            Text(
                '${relay.activePath.isEmpty ? 'Connecting' : relay.activePath}'
                '${relay.rttMs != null ? ' · ${relay.rttMs} ms' : ''}'
                '${relay.callState == 'active' ? (relay.lastAudioFrame != null && DateTime.now().difference(relay.lastAudioFrame!).inSeconds < 3 ? ' · audio flowing' : ' · waiting for audio…') : ''}',
                style: TextStyle(
                    color: (relay.rttMs ?? 0) > 400 ? red : teal, fontSize: 13)),
            if (relay.callState == 'active')
              Padding(padding: const EdgeInsets.only(top: 6),
                child: Text(
                    'audio ↓${relay.audioFrames} ↑${relay.audioTxFrames} · jitter ${relay.jitterMs.toStringAsFixed(0)}ms'
                    '${relay.gwAudioSent >= 0 ? ' · gateway ↓${relay.gwAudioSent} ↑${relay.gwAudioRecv}' : ''}'
                    '${relay.gwAudioSource.isNotEmpty ? ' · ${relay.gwAudioSource}' : ''}'
                    ' · peak ${relay.gwAudioPeak}${relay.gwAudioHeard ? ' heard' : ' NO SOUND YET'}',
                    style: const TextStyle(color: dim2, fontSize: 11))),
            if (relay.waitingNumber.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text('Call waiting: ${relay.waitingName.isNotEmpty ? relay.waitingName : relay.waitingNumber}',
                  style: const TextStyle(color: teal, fontSize: 15,
                      fontWeight: FontWeight.w600)),
              Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                if (relay.canSwapWaiting)
                  TextButton(
                      onPressed: () => relay.send({'type': 'swap_call'}),
                      child: const Text('Swap (hold current)',
                          style: TextStyle(color: green))),
                TextButton(
                    onPressed: () => relay.send({'type': 'reject_waiting'}),
                    child: const Text('Reject second call',
                        style: TextStyle(color: red))),
              ]),
              if (!relay.canSwapWaiting)
                const Text('Swap unavailable: this call cannot be put on hold',
                    style: TextStyle(color: dim2, fontSize: 12)),
            ],
            if (relay.heldNumber.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text('On hold: ${relay.heldNumber}',
                  style: const TextStyle(color: teal, fontSize: 15,
                      fontWeight: FontWeight.w600)),
              TextButton(
                  onPressed: () => relay.send({'type': 'swap_call'}),
                  child: const Text('Swap back',
                      style: TextStyle(color: green))),
            ],
            if (relay.recordingNow)
              const Padding(padding: EdgeInsets.only(top: 10),
                child: Text('● Recording on gateway (consent applies)',
                    style: TextStyle(color: red, fontSize: 13,
                        fontWeight: FontWeight.w700))),
            if ((relay.callState == 'active' || relay.callState == 'holding') && showDtmf) ...[
              const SizedBox(height: 18),
              _keypad((d) => relay.send({'type': 'dtmf', 'digit': d}),
                  size: 62),
            ],
            const SizedBox(height: 28),
            Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              if (relay.callState == 'ringing') ...[
                _roundBtn(green, Icons.call, () => relay.send({'type': 'answer'}), label: 'Answer call'),
                const SizedBox(width: 56),
              ],
              _roundBtn(red, Icons.call_end,
                  () => relay.send({'type': relay.callState == 'ringing' ? 'reject' : 'hangup'}),
                  label: relay.callState == 'ringing' ? 'Reject call' : 'End call'),
            ]),
            const SizedBox(height: 22),
            Wrap(alignment: WrapAlignment.center, spacing: 10, runSpacing: 10, children: [
              if (relay.callState == 'active' || relay.callState == 'holding') ...[
                OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                        foregroundColor: relay.muted ? red : platinum,
                        side: const BorderSide(color: cardBorderHi)),
                    icon: Icon(relay.muted ? Icons.mic_off : Icons.mic, size: 18),
                    label: Text(relay.muted ? 'Unmute' : 'Mute'),
                    onPressed: () => relay.send(
                        {'type': 'set_mute', 'muted': !relay.muted})),
                OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(foregroundColor: platinum,
                        side: const BorderSide(color: cardBorderHi)),
                    icon: Icon(relay.callState == 'holding'
                        ? Icons.play_arrow : Icons.pause, size: 18),
                    label: Text(relay.callState == 'holding' ? 'Resume' : 'Hold'),
                    onPressed: () => relay.send({'type': relay.callState == 'holding'
                        ? 'unhold_call' : 'hold_call'})),
              ],
              OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(foregroundColor: platinum,
                      side: const BorderSide(color: cardBorderHi)),
                  icon: Icon(speaker ? Icons.volume_up : Icons.hearing, size: 18),
                  label: Text(speaker ? 'Speaker' : 'Earpiece'),
                  onPressed: () => _setSpeaker(!speaker)),
              if (relay.callState == 'active' || relay.callState == 'holding') ...[
                OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(foregroundColor: platinum,
                        side: const BorderSide(color: cardBorderHi)),
                    icon: const Icon(Icons.dialpad, size: 18),
                    label: Text(showDtmf ? 'Hide keypad' : 'Keypad'),
                    onPressed: () => setState(() => showDtmf = !showDtmf)),
              ],
              if (relay.callState == 'ringing') ...[
                OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(foregroundColor: red,
                        side: const BorderSide(color: cardBorderHi)),
                    icon: const Icon(Icons.block, size: 18),
                    label: const Text('Block'),
                    onPressed: () {
                      relay.send({'type': 'block_number',
                          'number': relay.callNumber});
                      relay.send({'type': 'reject'});
                    }),
              ],
            ]),
            const Padding(padding: EdgeInsets.only(top: 8),
                child: Text('Earpiece reduces echo; Speaker is louder.',
                    style: TextStyle(color: dim2, fontSize: 12))),
            ])),
          ])),
      ]));

  Widget _roundBtn(Color c, IconData icon, VoidCallback? onTap,
          {double size = 72, String label = ''}) =>
      Semantics(button: true, label: label,
        child: Material(color: c, shape: const CircleBorder(),
        child: InkWell(customBorder: const CircleBorder(),
          onTap: onTap == null ? null : () {
            if (hapticsOn) HapticFeedback.mediumImpact();
            onTap();
          },
          child: SizedBox(width: size, height: size,
            child: Icon(icon, color: Colors.white, size: size * 0.44)))));

  static const _letters = {'2': 'ABC', '3': 'DEF', '4': 'GHI', '5': 'JKL',
    '6': 'MNO', '7': 'PQRS', '8': 'TUV', '9': 'WXYZ', '0': '+'};

  /// iOS Phone keypad: large translucent graphite circles, digit over
  /// letters, waves showing through each key.
  Widget _keypad(void Function(String) onKey,
      {double size = 76, void Function(String)? onLongKey}) {
    const rows = [['1', '2', '3'], ['4', '5', '6'], ['7', '8', '9'], ['*', '0', '#']];
    return Column(mainAxisSize: MainAxisSize.min, children: [
      for (final row in rows)
        Padding(padding: const EdgeInsets.only(bottom: 14),
          child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            for (final d in row) ...[
              _key(d, size, onKey, onLongKey: onLongKey),
              if (d != row.last) const SizedBox(width: 26),
            ],
          ])),
    ]);
  }

  Widget _key(String d, double size, void Function(String) onKey,
          {void Function(String)? onLongKey}) =>
      Semantics(button: true,
        label: 'Digit $d${_letters[d] != null ? ' ${_letters[d]}' : ''}',
        child: Material(
      color: Colors.transparent, shape: const CircleBorder(),
      child: InkWell(customBorder: const CircleBorder(),
        onTap: () {
          if (hapticsOn) HapticFeedback.lightImpact();
          onKey(d);
        },
        onLongPress: d == '0'
            ? () => onKey('+')
            : (onLongKey != null && '23456789'.contains(d)
                ? () => onLongKey(d)
                : null),
        child: Container(width: size, height: size,
          decoration: BoxDecoration(shape: BoxShape.circle,
              gradient: cardGradient(), border: Border.all(color: cardBorder)),
          child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
            Text(d, style: TextStyle(color: ink, fontSize: size * 0.42,
                fontWeight: FontWeight.w500, height: 1.0)),
            if (onLongKey != null && speedDial[d] != null)
              Text(initialsOf(speedDial[d]!.split('|').first),
                  style: TextStyle(color: teal,
                      fontSize: size * 0.15, fontWeight: FontWeight.w800,
                      height: 1.1))
            else if (_letters[d] != null)
              Text(_letters[d]!, style: TextStyle(color: dim,
                  fontSize: size * 0.13, letterSpacing: 2.2,
                  fontWeight: FontWeight.w600, height: 1.1)),
          ])))));

  void _speedDial(String digit) {
    final assigned = speedDial[digit];
    if (assigned != null && dial.isEmpty) {
      relay.send({'type': 'dial', 'number': assigned.split('|').last});
      return;
    }
    // Assign: pick from favourites/contacts or type a number.
    final ctrl = TextEditingController(
        text: assigned?.split('|').last ?? dial);
    final nameCtrl = TextEditingController(
        text: assigned?.split('|').first ?? '');
    showDialog<void>(context: context, builder: (ctx) => AlertDialog(
          backgroundColor: graphiteCard,
          title: Text('Speed dial $digit',
              style: const TextStyle(color: ink)),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(controller: nameCtrl,
                style: const TextStyle(color: ink),
                decoration: const InputDecoration(labelText: 'Name')),
            TextField(controller: ctrl,
                style: const TextStyle(color: ink),
                keyboardType: TextInputType.phone,
                decoration: const InputDecoration(labelText: 'Number')),
            if (favourites.isNotEmpty) ...[
              const SizedBox(height: 10),
              Wrap(spacing: 6, children: [
                for (final f in favourites.take(6))
                  ActionChip(
                    label: Text(f.split('|').first),
                    onPressed: () {
                      nameCtrl.text = f.split('|').first;
                      ctrl.text = f.split('|').last;
                    }),
              ]),
            ],
          ]),
          actions: [
            if (assigned != null)
              TextButton(onPressed: () async {
                setState(() => speedDial.remove(digit));
                await _saveLocal();
                if (ctx.mounted) Navigator.pop(ctx);
              }, child: const Text('Clear', style: TextStyle(color: red))),
            TextButton(onPressed: () => Navigator.pop(ctx),
                child: const Text('Cancel')),
            TextButton(onPressed: () async {
              if (ctrl.text.trim().isEmpty) return;
              setState(() => speedDial[digit] =
                  '${nameCtrl.text.trim()}|${ctrl.text.trim()}');
              await _saveLocal();
              if (ctx.mounted) Navigator.pop(ctx);
            }, child: const Text('Save', style: TextStyle(color: green))),
          ],
        ));
  }

  Widget dialer() {
    // T9 contact search: typed digits match contact names/numbers.
    final matches = dial.length >= 2
        ? relay.contacts.where((e) {
            final m = e as Map;
            return t9Match('${m['name']}', '${m['number']}', dial);
          }).take(4).toList()
        : const <dynamic>[];
    return Column(children: [
        const Spacer(),
        SizedBox(height: 52, child: Center(child: Text(dial,
            style: const TextStyle(color: ink, fontSize: 40,
                fontWeight: FontWeight.w500, letterSpacing: 1)))),
        if (matches.isNotEmpty)
          SizedBox(height: 150, child: ListView(children: [
            for (final e in matches)
              GlassCard(child: ListTile(dense: true,
                leading: avatar('${(e as Map)['name']}', '${e['number']}',
                    radius: 16, photo: e['photo'] as String?),
                title: Text('${e['name']}',
                    style: const TextStyle(color: ink, fontWeight: FontWeight.w600)),
                subtitle: Text('${e['number']}',
                    style: const TextStyle(color: dim)),
                trailing: const Icon(Icons.call, color: green),
                onTap: () => relay.send(
                    {'type': 'dial', 'number': '${e['number']}'}),
              )),
          ]))
        else
          const SizedBox(height: 18),
        _keypad((d) => setState(() => dial += d),
            onLongKey: _speedDial),
        const Text('Long-press 2-9: speed dial · type to search contacts (T9)',
            style: TextStyle(color: dim2, fontSize: 11)),
        const SizedBox(height: 6),
        const SizedBox(height: 4),
        SizedBox(width: 76 + 26 + 76 + 26 + 76, child: Row(children: [
          const SizedBox(width: 76),
          const SizedBox(width: 26),
          _roundBtn(green, Icons.call,
              dial.isEmpty ? null : () => relay.send({'type': 'dial', 'number': dial})),
          const SizedBox(width: 26),
          SizedBox(width: 76, child: dial.isEmpty ? null : IconButton(
              icon: const Icon(Icons.backspace_outlined, color: dim, size: 28),
              onPressed: () => setState(() =>
                  dial = dial.substring(0, dial.length - 1)))),
        ])),
        const Spacer(),
      ]);
  }

  Widget _empty(String t) => Center(child: Padding(
      padding: const EdgeInsets.all(24),
      child: Text(t, textAlign: TextAlign.center,
          style: const TextStyle(color: dim))));

  /// Favourites live at the top of Contacts (starred section) since
  /// v1.6.1 — the dock is 5 tabs: Recents, Contacts, Keypad,
  /// Messages, Settings. Tap-to-call and star/unstar retained.
  List<Widget> favouriteCards() {
    if (favourites.isEmpty) return const [];
    final q = search.toLowerCase();
    final shown = favourites.where((f) =>
        q.isEmpty || f.toLowerCase().contains(q)).toList();
    if (shown.isEmpty) return const [];
    return [
      const Padding(padding: EdgeInsets.fromLTRB(20, 6, 16, 6),
          child: Text('FAVOURITES',
              style: TextStyle(color: teal, fontSize: 11,
                  fontWeight: FontWeight.w800, letterSpacing: 1.6))),
      for (final f in shown)
        GlassCard(child: ListTile(
          leading: avatar(f.split('|').first, f.split('|').last),
          title: Text(f.split('|').first.isEmpty
                  ? f.split('|').last : f.split('|').first,
              style: const TextStyle(color: ink,
                  fontWeight: FontWeight.w600)),
          subtitle: Text(f.split('|').last,
              style: const TextStyle(color: dim)),
          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
            IconButton(icon: const Icon(Icons.star,
                    color: Color(0xFFFFC94D)),
                onPressed: () => toggleFavourite(
                    f.split('|').first, f.split('|').last)),
            IconButton(icon: const Icon(Icons.call, color: green),
                onPressed: () => relay.send(
                    {'type': 'dial', 'number': f.split('|').last})),
          ]),
          onTap: () => relay.send(
              {'type': 'dial', 'number': f.split('|').last}),
        )),
      const Padding(padding: EdgeInsets.fromLTRB(20, 10, 16, 6),
          child: Text('ALL CONTACTS',
              style: TextStyle(color: teal, fontSize: 11,
                  fontWeight: FontWeight.w800, letterSpacing: 1.6))),
    ];
  }

  String _noteKey(Map e) => '${e['number']}|${e['date']}';
  void _editNote(Map e) {
    final key = _noteKey(e);
    final ctrl = TextEditingController(text: callNotes[key] ?? '');
    showDialog<void>(context: context, builder: (ctx) => AlertDialog(
          backgroundColor: graphiteCard,
          title: Text('Call note — ${e['name']?.toString().isNotEmpty == true ? e['name'] : e['number']}',
              style: const TextStyle(color: ink, fontSize: 16)),
          content: TextField(controller: ctrl, maxLines: 3,
              style: const TextStyle(color: ink),
              decoration: const InputDecoration(
                  hintText: 'e.g. asked about flour price, call Friday')),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx),
                child: const Text('Cancel')),
            TextButton(onPressed: () async {
              setState(() {
                if (ctrl.text.trim().isEmpty) {
                  callNotes.remove(key);
                } else {
                  callNotes[key] = ctrl.text.trim();
                }
              });
              await _saveLocal();
              if (ctx.mounted) Navigator.pop(ctx);
            }, child: const Text('Save', style: TextStyle(color: green))),
          ],
        ));
  }

  Widget recents() {
    final openShop = relay.shopQueue
        .where((e) => (e as Map)['done'] != true).toList();
    var list = relay.callLog;
    if (recentsSearch.isNotEmpty) {
      final q = recentsSearch.toLowerCase();
      list = list.where((e) {
        final m = e as Map;
        return '${m['name']} ${m['number']} ${callNotes[_noteKey(m)] ?? ''}'
            .toLowerCase().contains(q);
      }).toList();
    }
    return Column(children: [
      Padding(padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: TextField(
              style: const TextStyle(color: ink),
              decoration: const InputDecoration(hintText: 'Search recents',
                  prefixIcon: Icon(Icons.search, color: dim)),
              onChanged: (v) => setState(() => recentsSearch = v))),
      Expanded(child: ListView(
          padding: const EdgeInsets.symmetric(vertical: 8), children: [
        if (openShop.isNotEmpty) ...[
          const Padding(padding: EdgeInsets.fromLTRB(20, 6, 16, 6),
              child: Text('SHOP MODE — MISSED CUSTOMERS TO CALL BACK',
                  style: TextStyle(color: teal, fontSize: 11,
                      fontWeight: FontWeight.w800, letterSpacing: 1.6))),
          for (final e in openShop)
            GlassCard(child: ListTile(
              leading: avatar('${(e as Map)['name']}', '${e['number']}'),
              title: Text(
                  '${e['name']?.toString().isNotEmpty == true ? e['name'] : e['number']}'
                  '${(e['count'] as num? ?? 1) > 1 ? ' ×${e['count']}' : ''}',
                  style: const TextStyle(color: ink,
                      fontWeight: FontWeight.w600)),
              subtitle: Text('${e['number']} · missed '
                  '${DateTime.fromMillisecondsSinceEpoch((e['date'] as num).toInt()).day}/'
                  '${DateTime.fromMillisecondsSinceEpoch((e['date'] as num).toInt()).month} '
                  '${DateTime.fromMillisecondsSinceEpoch((e['date'] as num).toInt()).hour.toString().padLeft(2, '0')}:'
                  '${DateTime.fromMillisecondsSinceEpoch((e['date'] as num).toInt()).minute.toString().padLeft(2, '0')}',
                  style: const TextStyle(color: dim)),
              trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                IconButton(icon: const Icon(Icons.check_circle_outline,
                        color: teal),
                    tooltip: 'Mark done',
                    onPressed: () =>
                        relay.send({'type': 'shop_done', 'id': '${e['id']}'})),
                IconButton(icon: const Icon(Icons.call, color: green),
                    tooltip: 'Call back',
                    onPressed: () => relay.send(
                        {'type': 'dial', 'number': '${e['number']}'})),
              ]),
            )),
          const SizedBox(height: 10),
        ],
        if (list.isEmpty)
          Padding(padding: const EdgeInsets.all(24),
              child: Text(recentsSearch.isEmpty
                  ? 'No recent calls yet.\nConnect to the gateway to sync.'
                  : 'No recents match "$recentsSearch".',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: dim))),
        for (final raw in list) ...[
          Builder(builder: (_) {
            final e = raw as Map;
            final kind = e['kind'] == 3 ? 'Missed'
                : e['kind'] == 2 ? 'Outgoing' : 'Incoming';
            final dt = DateTime.fromMillisecondsSinceEpoch(e['date'] as int);
            final note = callNotes[_noteKey(e)];
            return GlassCard(child: ListTile(
              leading: avatar('${e['name'] ?? ''}', '${e['number']}'),
              title: Text('${(e['name'] as String?)?.isNotEmpty == true ? e['name'] : e['number']}',
                  style: TextStyle(color: e['kind'] == 3 ? red : ink,
                      fontWeight: FontWeight.w600)),
              subtitle: Text('$kind · ${dt.day}/${dt.month} ${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}'
                  '${note != null ? '\nNote: $note' : ''}',
                  style: const TextStyle(color: dim)),
              isThreeLine: note != null,
              trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                IconButton(icon: Icon(
                        note != null ? Icons.sticky_note_2 : Icons.note_add_outlined,
                        color: note != null ? teal : dim, size: 20),
                    tooltip: 'Call note',
                    onPressed: () => _editNote(e)),
                IconButton(icon: const Icon(Icons.block, color: dim, size: 20),
                    tooltip: 'Block this number',
                    onPressed: () {
                      relay.send({'type': 'block_number', 'number': '${e['number']}'});
                      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                          content: Text('${e['number']} blocked — future calls auto-rejected')));
                    }),
                IconButton(icon: const Icon(Icons.call, color: green),
                    onPressed: () => relay.send({'type': 'dial', 'number': '${e['number']}'})),
              ]),
              onLongPress: () => _editNote(e),
            ));
          }),
        ],
      ])),
    ]);
  }

  // OTP/code extraction: prefer a 4-8 digit code near otp/code/pin words.
  String? extractOtp(String body) => extractOtpCode(body);

  void copyOtp(String otp) {
    Clipboard.setData(ClipboardData(text: otp));
    ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('OTP $otp copied')));
  }

  Widget messages() {
    final spamCount = relay.sms
        .where((e) => (e as Map)['spam'] == true && e['threadHead'] == true)
        .length;
    final pendingSched = relay.scheduledSms
        .where((e) => (e as Map)['sent'] != true).toList();
    var heads = relay.sms.where((e) =>
        (e as Map)['threadHead'] == true &&
        ((e['spam'] == true) == showSpam)).toList();
    if (smsSearch.isNotEmpty) {
      heads = heads.where((e) {
        final m = e as Map;
        return '${m['address']} ${m['body']}'
            .toLowerCase().contains(smsSearch.toLowerCase());
      }).toList();
    }
    return Column(children: [
      Padding(padding: const EdgeInsets.fromLTRB(16, 8, 16, 4), child: TextField(
          style: const TextStyle(color: ink),
          decoration: const InputDecoration(hintText: 'Search messages',
              prefixIcon: Icon(Icons.search, color: dim)),
          onChanged: (v) => setState(() => smsSearch = v))),
      Padding(padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
          child: Row(children: [
            ChoiceChip(
              label: const Text('Inbox'),
              selected: !showSpam,
              onSelected: (_) => setState(() => showSpam = false)),
            const SizedBox(width: 8),
            ChoiceChip(
              label: Text('Spam${spamCount > 0 ? ' ($spamCount)' : ''}'),
              selected: showSpam,
              onSelected: (_) => setState(() => showSpam = true)),
            const Spacer(),
            TextButton.icon(
              icon: const Icon(Icons.add, size: 16),
              label: const Text('Template'),
              onPressed: _addTemplate),
          ])),
      if (pendingSched.isNotEmpty)
        Padding(padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
            child: GlassCard(margin: EdgeInsets.zero, child: Column(children: [
              const ListTile(dense: true,
                leading: Icon(Icons.schedule, color: teal),
                title: Text('Scheduled SMS (gateway sends)',
                    style: TextStyle(color: ink, fontWeight: FontWeight.w600))),
              for (final e in pendingSched)
                ListTile(dense: true,
                  title: Text('${(e as Map)['to']}: ${e['body']}',
                      style: const TextStyle(color: ink), maxLines: 1,
                      overflow: TextOverflow.ellipsis),
                  subtitle: Text(
                      DateTime.fromMillisecondsSinceEpoch((e['at'] as num).toInt())
                          .toString().substring(0, 16),
                      style: const TextStyle(color: dim)),
                  trailing: TextButton(
                    onPressed: () => relay.send(
                        {'type': 'cancel_scheduled', 'id': '${e['id']}'}),
                    child: const Text('Cancel',
                        style: TextStyle(color: red)))),
            ]))),
      Expanded(child: heads.isEmpty
          ? _empty(smsSearch.isEmpty
              ? (showSpam
                  ? 'Spam folder empty.\nKeyword matches land here (Settings → Smart rules).'
                  : 'No messages yet.\nSMS and OTPs from the SIM appear here.')
              : 'No messages match "$smsSearch".')
          : ListView.builder(padding: const EdgeInsets.symmetric(vertical: 8),
              itemCount: heads.length, itemBuilder: (_, i) {
              final e = heads[i] as Map;
              final otp = extractOtp('${e['body']}');
              return GlassCard(child: ListTile(
                leading: avatar('', '${e['address']}'),
                title: Text('${e['address']}${e['mms'] == true ? ' · MMS' : ''}',
                    style: const TextStyle(color: ink,
                    fontWeight: FontWeight.w600)),
                subtitle: Text(
                    '${(e['subject'] ?? '').toString().isNotEmpty ? '${e['subject']}\n' : ''}${e['body']}',
                    maxLines: 2,
                    style: const TextStyle(color: dim)),
                trailing: otp == null ? null : TextButton(
                    onPressed: () => copyOtp(otp),
                    child: Text('Copy OTP\n$otp', textAlign: TextAlign.center,
                        style: const TextStyle(color: teal, fontSize: 12,
                            fontWeight: FontWeight.w700))),
                onTap: () => openThread('${e['address']}'),
              ));
            })),
    ]);
  }

  void _addTemplate() {
    final ctrl = TextEditingController();
    showDialog<void>(context: context, builder: (ctx) => AlertDialog(
          backgroundColor: graphiteCard,
          title: const Text('New SMS template',
              style: TextStyle(color: ink)),
          content: TextField(controller: ctrl, maxLines: 3,
              style: const TextStyle(color: ink),
              decoration: const InputDecoration(hintText: 'Template text')),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx),
                child: const Text('Cancel')),
            TextButton(onPressed: () async {
              if (ctrl.text.trim().isEmpty) return;
              setState(() => templates = [...templates, ctrl.text.trim()]);
              await _saveLocal();
              if (ctx.mounted) Navigator.pop(ctx);
            }, child: const Text('Save', style: TextStyle(color: green))),
          ],
        ));
  }
  Future<void> _scheduleSms(String address, String body) async {
    final now = DateTime.now();
    final date = await showDatePicker(context: context,
        initialDate: now, firstDate: now,
        lastDate: now.add(const Duration(days: 365)));
    if (date == null || !mounted) return;
    final time = await showTimePicker(context: context,
        initialTime: TimeOfDay.fromDateTime(now.add(const Duration(hours: 1))));
    if (time == null) return;
    final at = DateTime(date.year, date.month, date.day, time.hour, time.minute);
    if (at.isBefore(DateTime.now())) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Pick a future time for the scheduled SMS')));
      }
      return;
    }
    relay.send({'type': 'schedule_sms', 'to': address, 'body': body,
        'at': at.millisecondsSinceEpoch,
        'id': 'sched-${DateTime.now().millisecondsSinceEpoch}'});
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('SMS scheduled for ${at.toString().substring(0, 16)} — gateway sends it')));
    }
  }

  void openThread(String address) {
    final ctrl = TextEditingController();
    showModalBottomSheet(context: context, isScrollControlled: true,
        backgroundColor: Colors.transparent,
        builder: (ctx) => StatefulBuilder(builder: (ctx, setSheet) {
              final thread = relay.sms.where((e) => (e as Map)['address'] == address).toList().reversed.toList();
              return Container(
                decoration: BoxDecoration(gradient: cardGradient(modalAlpha),
                    borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
                    border: Border.all(color: cardBorder)),
                padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
                child: SizedBox(height: 560, child: Column(children: [
                    Padding(padding: const EdgeInsets.fromLTRB(16, 16, 8, 8),
                        child: Row(children: [
                          avatar('', address),
                          const SizedBox(width: 12),
                          Expanded(child: Text(address,
                              style: const TextStyle(color: ink,
                                  fontSize: 20, fontWeight: FontWeight.w700))),
                          IconButton(
                            icon: const Icon(Icons.share, color: platinum),
                            tooltip: 'Export conversation',
                            onPressed: () async {
                              final text = exportConversation(address,
                                  relay.sms.where((e) =>
                                      (e as Map)['address'] == address).toList());
                              try {
                                await Relay.audioChannel
                                    .invokeMethod('share_text', text);
                              } catch (_) {
                                await Clipboard.setData(
                                    ClipboardData(text: text));
                                if (mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                      const SnackBar(content: Text(
                                          'Conversation copied to clipboard')));
                                }
                              }
                            }),
                        ])),
                    Expanded(child: ListView.builder(itemCount: thread.length, itemBuilder: (_, i) {
                      final e = thread[i] as Map; final mine = e['kind'] == 2;
                      return Align(alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
                          child: Container(margin: const EdgeInsets.all(6),
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                  color: mine ? green.withOpacity(0.22)
                                      : graphiteCard.withOpacity(0.65),
                                  border: Border.all(color: cardBorder),
                                  borderRadius: BorderRadius.circular(16)),
                              child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min, children: [
                                if ((e['subject'] ?? '').toString().isNotEmpty)
                                  Text('${e['subject']}',
                                      style: const TextStyle(color: teal,
                                          fontWeight: FontWeight.w700)),
                                if ((e['image'] ?? '').toString().isNotEmpty)
                                  Padding(padding: const EdgeInsets.only(bottom: 6),
                                    child: ClipRRect(
                                      borderRadius: BorderRadius.circular(10),
                                      child: Image.memory(
                                          base64Decode('${e['image']}'),
                                          width: 200, fit: BoxFit.cover,
                                          errorBuilder: (_, __, ___) =>
                                              const Text('[MMS image]',
                                                  style: TextStyle(color: dim))))),
                                Text('${e['body']}',
                                    style: const TextStyle(color: ink)),
                                if (!mine && extractOtp('${e['body']}') != null)
                                  TextButton(
                                      onPressed: () =>
                                          copyOtp(extractOtp('${e['body']}')!),
                                      child: Text(
                                          'Copy OTP ${extractOtp('${e['body']}')}',
                                          style: const TextStyle(color: teal,
                                              fontWeight: FontWeight.w700))),
                              ])));
                    })),
                    if (templates.isNotEmpty)
                      SizedBox(height: 42, child: ListView(
                          scrollDirection: Axis.horizontal,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          children: [
                            for (final t in templates)
                              Padding(padding: const EdgeInsets.only(right: 6),
                                child: ActionChip(
                                  label: Text(t, overflow: TextOverflow.ellipsis),
                                  onPressed: () => ctrl.text = t)),
                          ])),
                    Padding(padding: const EdgeInsets.all(10), child: Row(children: [
                      IconButton(icon: const Icon(Icons.schedule, color: teal),
                          tooltip: 'Schedule SMS',
                          onPressed: () {
                            if (ctrl.text.trim().isEmpty) return;
                            _scheduleSms(address, ctrl.text.trim());
                            ctrl.clear();
                          }),
                      Expanded(child: TextField(controller: ctrl,
                          style: const TextStyle(color: ink),
                          decoration: const InputDecoration(hintText: 'Message'))),
                      IconButton(icon: const Icon(Icons.send, color: green), onPressed: () {
                        if (ctrl.text.trim().isEmpty) return;
                        final id = DateTime.now().millisecondsSinceEpoch.toString();
                        relay.send({'type': 'send_sms', 'to': address, 'body': ctrl.text.trim(), 'id': id});
                        relay.sms.insert(0, {'address': address, 'body': ctrl.text.trim(),
                            'date': DateTime.now().millisecondsSinceEpoch, 'kind': 2, 'threadHead': false});
                        ctrl.clear(); setSheet(() {}); setState(() {});
                      }),
                    ])),
                  ])));
            }));
  }

  Widget contactsTab() {
    final list = relay.contacts.where((e) {
      final m = e as Map;
      return '${m['name']} ${m['number']}'.toLowerCase().contains(search.toLowerCase());
    }).toList();
    return Column(children: [
      Padding(padding: const EdgeInsets.fromLTRB(16, 8, 16, 4), child: TextField(
          style: const TextStyle(color: ink),
          decoration: const InputDecoration(hintText: 'Search contacts',
              prefixIcon: Icon(Icons.search, color: dim)),
          onChanged: (v) => setState(() => search = v))),
      Expanded(child: (list.isEmpty && favouriteCards().isEmpty)
          ? _empty('No contacts synced yet.')
          : ListView(padding: const EdgeInsets.symmetric(vertical: 8),
              children: [
              ...favouriteCards(),
              for (final e in list.cast<Map>())
              GlassCard(child: ListTile(
                leading: avatar('${e['name']}', '${e['number']}',
                    photo: e['photo'] as String?),
                title: Text('${e['name']}', style: const TextStyle(color: ink,
                    fontWeight: FontWeight.w600)),
                subtitle: Text('${e['number']}', style: const TextStyle(color: dim)),
                trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                  IconButton(
                      icon: Icon(isFavourite('${e['number']}')
                              ? Icons.star : Icons.star_outline,
                          color: isFavourite('${e['number']}')
                              ? const Color(0xFFFFC94D) : dim),
                      onPressed: () => toggleFavourite('${e['name']}', '${e['number']}')),
                  IconButton(icon: const Icon(Icons.chat_bubble_outline, color: dim),
                      onPressed: () => openThread('${e['number']}')),
                  IconButton(icon: const Icon(Icons.call, color: green),
                      onPressed: () => relay.send({'type': 'dial', 'number': '${e['number']}'})),
                ]),
              )),
              ])),
    ]);
  }

  Widget _section(String t) => Padding(padding: const EdgeInsets.only(top: 8, bottom: 10),
      child: Row(children: [
        Text(t.toUpperCase(), style: const TextStyle(color: dim, fontSize: 10,
            fontWeight: FontWeight.w700, letterSpacing: 2.8)),
        const SizedBox(width: 12),
        Expanded(child: Container(height: 1, color: platinum.withOpacity(0.1))),
      ]));

  Widget _healthRow(String title, bool ok, String hint) => ListTile(
        dense: true,
        leading: Icon(ok ? Icons.check_circle : Icons.error_outline,
            color: ok ? green : red, size: 20),
        title: Text(title, style: const TextStyle(color: ink)),
        subtitle: hint.isEmpty
            ? null
            : Text(hint, style: const TextStyle(color: dim)),
      );


  /// v1.6.0 first-run wizard. Shown once (pref 'onboarded'), can be
  /// skipped, and never blocks an incoming call screen.
  Widget onboardingOverlay() {
    const pages = <(String, String, IconData)>[
      ('Your SIM, on this iPhone',
       'SIM Relay keeps your SIM in the Android gateway phone and turns '
       'this iPhone into the handset: calls, SMS and OTPs over Wi-Fi or '
       'the internet, end-to-end encrypted.',
       Icons.sim_card_outlined),
      ('Set up the gateway phone',
       'On the Android phone: install SIM Relay Gateway, grant the '
       'permissions, tap "Set as default phone app" (needed to answer '
       'and end calls), set the call-control PIN, and allow background / '
       'battery exemption so Samsung does not kill it.',
       Icons.phone_android_outlined),
      ('Pair this iPhone',
       'In Settings, scan the QR code on the gateway screen. The QR '
       'carries the pairing secret that makes the encryption strong. '
       'Typing the 8-character code also works, but is weaker.',
       Icons.qr_code_scanner),
      ('Know the limits',
       'Keep this app backgrounded (do not swipe it away): a force-quit '
       'app cannot ring — VoIP push needs a paid Apple developer '
       'account. USSD and emergency calls do not relay. A second '
       'gateway line and a web client (browser handset) are in '
       'Settings / About.',
       Icons.info_outline),
    ];
    final page = pages[onboardPage.clamp(0, pages.length - 1)];
    Future<void> finish({bool goSettings = false}) async {
      final p = await SharedPreferences.getInstance();
      await p.setBool('onboarded', true);
      if (!mounted) return;
      setState(() {
        showOnboarding = false;
        if (goSettings) tab = 4;
      });
    }
    return Positioned.fill(child: Stack(children: [
      const Positioned.fill(child: ColoredBox(color: bg)),
      const Positioned.fill(child: AsciiWaves()),
      SafeArea(child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 18, 24, 28),
        child: Column(children: [
          Row(children: [
            const Text('Welcome to SIM Relay',
                style: TextStyle(color: ink, fontSize: 20,
                    fontWeight: FontWeight.w700)),
            const Spacer(),
            TextButton(onPressed: () => finish(),
                child: const Text('Skip', style: TextStyle(color: dim))),
          ]),
          const Spacer(),
          Icon(page.$3, color: teal, size: 64),
          const SizedBox(height: 22),
          Text(page.$1, textAlign: TextAlign.center,
              style: const TextStyle(color: ink, fontSize: 26,
                  fontWeight: FontWeight.w700)),
          const SizedBox(height: 14),
          Text(page.$2, textAlign: TextAlign.center,
              style: const TextStyle(color: dim, fontSize: 15, height: 1.5)),
          const Spacer(),
          Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            for (var i = 0; i < pages.length; i++)
              Container(
                width: 8, height: 8,
                margin: const EdgeInsets.symmetric(horizontal: 4),
                decoration: BoxDecoration(shape: BoxShape.circle,
                    color: i == onboardPage ? platinum : dim2)),
          ]),
          const SizedBox(height: 20),
          SizedBox(width: double.infinity, child: FilledButton(
            style: FilledButton.styleFrom(backgroundColor: platinum,
                foregroundColor: bg,
                padding: const EdgeInsets.symmetric(vertical: 15),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14))),
            onPressed: () {
              if (hapticsOn) HapticFeedback.lightImpact();
              if (onboardPage < pages.length - 1) {
                setState(() => onboardPage++);
              } else {
                finish(goSettings: true);
              }
            },
            child: Text(onboardPage < pages.length - 1
                    ? 'Next' : 'Pair in Settings',
                style: const TextStyle(fontWeight: FontWeight.w800)))),
        ]),
      )),
    ]));
  }

  /// v1.6.0 biometric gate for Settings (optional toggle). Face/Touch
  /// ID with device-passcode fallback via LocalAuthentication in the
  /// native overlay; no entitlement needed for sideloading.
  Widget settingsGate() {
    if (!biometricLock || settingsUnlocked) return settings();
    if (!_authPrompted) {
      _authPrompted = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _unlockSettings());
    }
    return Center(child: Padding(
      padding: const EdgeInsets.all(28),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        const Icon(Icons.lock_outline, color: teal, size: 52),
        const SizedBox(height: 16),
        const Text('Settings locked',
            style: TextStyle(color: ink, fontSize: 20,
                fontWeight: FontWeight.w700)),
        const SizedBox(height: 8),
        const Text('Unlock with Face ID / Touch ID or your passcode to '
            'change pairing, gateways and security settings.',
            textAlign: TextAlign.center,
            style: TextStyle(color: dim, height: 1.5)),
        const SizedBox(height: 20),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: platinum,
              foregroundColor: bg),
          onPressed: _unlockSettings,
          child: const Text('Unlock',
              style: TextStyle(fontWeight: FontWeight.w800))),
      ]),
    ));
  }

  Future<void> _unlockSettings() async {
    String result;
    try {
      result = await Relay.audioChannel
              .invokeMethod<String>('biometric_auth') ?? 'unavailable';
    } catch (e) {
      result = 'unavailable:$e';
    }
    if (!mounted) return;
    if (result == 'ok') {
      setState(() => settingsUnlocked = true);
      relay.diag('Settings unlocked (biometric/passcode)');
    } else if (result.startsWith('unavailable')) {
      // No biometrics/passcode on this device: never lock the user
      // out of their own settings — disable the gate and say so.
      final p = await SharedPreferences.getInstance();
      await p.setBool('biometricSettings', false);
      if (!mounted) return;
      setState(() { biometricLock = false; settingsUnlocked = true; });
      relay.diag('Biometric lock unavailable ($result) — gate disabled');
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Face/Touch ID unavailable on this device — '
              'Settings lock turned off.')));
    } else {
      relay.diag('Settings unlock not completed: $result');
    }
  }

  /// v1.6.0 update checker: reads the public SideStore source and
  /// compares its version with this build. Read-only; installing is
  /// still done in SideStore.
  Future<void> checkForUpdate() async {
    setState(() { checkingUpdate = true; updateStatus = 'Checking…'; });
    try {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 10);
      final req = await client.getUrl(Uri.parse(sideStoreSourceUrl));
      final resp = await req.close();
      final body = await resp.transform(utf8.decoder).join();
      client.close();
      final json = jsonDecode(body) as Map<String, dynamic>;
      final apps = json['apps'] as List;
      final latest = '${(apps.first as Map)['version']}';
      if (!mounted) return;
      setState(() {
        checkingUpdate = false;
        updateStatus = compareVersions(latest, appVersion) > 0
            ? 'Update available: v$latest (this build v$appVersion). '
                'Update in SideStore, and update the gateway APK too.'
            : 'Up to date — v$appVersion is the latest in the source.';
      });
      relay.diag('Update check: latest v$latest, this v$appVersion');
    } catch (e) {
      if (!mounted) return;
      setState(() {
        checkingUpdate = false;
        updateStatus = 'Could not check (no internet?): $e';
      });
    }
  }

  /// Persist pairing fields into the ACTIVE gateway profile (creating
  /// or migrating one if needed) and mirror them to legacy keys.
  Future<void> saveActiveGatewayPairing(
    SharedPreferences p, {
    required String code,
    required String host,
    required String relayUrl,
    required String mode,
    String? secret,
    bool clearSecret = false,
  }) async {
    var gateways = decodeGateways(p.getString('gateways'));
    if (gateways.isEmpty) {
      final mig = migrateLegacyGateway(
        code: p.getString('code') ?? '', host: p.getString('host') ?? '',
        relayUrl: p.getString('relayUrl') ?? Relay.defaultRelayUrl,
        mode: p.getString('mode') ?? 'auto',
        secret: p.getString('pairSecret') ?? '');
      gateways = mig != null
          ? [mig]
          : [GatewayProfile(id: 'gw-${DateTime.now().millisecondsSinceEpoch}',
              name: 'Gateway 1')];
    }
    final active = activeGateway(gateways, p.getString('activeGatewayId') ?? '')!;
    active.code = code.trim().toUpperCase();
    active.host = host.trim();
    active.relayUrl = relayUrl.trim();
    active.mode = mode;
    if (clearSecret) active.secret = '';
    if (secret != null && secret.isNotEmpty) active.secret = secret;
    await p.setString('gateways', encodeGateways(gateways));
    await p.setString('activeGatewayId', active.id);
    await p.setString('code', active.code);
    await p.setString('host', active.host);
    await p.setString('relayUrl', active.relayUrl);
    await p.setString('mode', active.mode);
    if (active.secret.isEmpty) {
      await p.remove('pairSecret');
    } else {
      await p.setString('pairSecret', active.secret);
    }
  }

  Widget settings() => FutureBuilder<SharedPreferences>(
      future: SharedPreferences.getInstance(),
      builder: (ctx, snap) {
        if (!snap.hasData) return const Center(
            child: CircularProgressIndicator(color: platinum));
        final p = snap.data!;
        // v1.6.0: pairing fields edit the ACTIVE gateway profile.
        final gateways = decodeGateways(p.getString('gateways'));
        final activeId = p.getString('activeGatewayId') ?? '';
        final activeGw = activeGateway(gateways, activeId);
        final code = TextEditingController(
            text: activeGw?.code ?? p.getString('code') ?? '');
        final host = TextEditingController(
            text: activeGw?.host ?? p.getString('host') ?? '');
        final relayUrl = TextEditingController(
            text: (activeGw != null && activeGw.relayUrl.isNotEmpty)
                ? activeGw.relayUrl
                : p.getString('relayUrl') ?? Relay.defaultRelayUrl);
        final devName = TextEditingController(text: p.getString('deviceName') ?? 'iPhone');
        var mode = activeGw?.mode ?? p.getString('mode') ?? 'auto';
        var keepalive = p.getBool('keepalive') ?? true;
        final pasteCtrl = TextEditingController();
        Widget field(TextEditingController c, String label) => Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: TextField(controller: c, style: const TextStyle(color: ink),
                decoration: InputDecoration(labelText: label)));
        return StatefulBuilder(builder: (ctx, setSheet) =>
            ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 24), children: [
              // Separate pages: only related sections per page.
              Wrap(spacing: 8, children: [
                for (final (i, label) in [(0,'Home'),(1,'Relay'),(2,'SIMs'),(3,'Logs'),(4,'More')])
                  ChoiceChip(label: Text(label), selected: settingsPage == i,
                      onSelected: (_) => setState(() => settingsPage = i)),
              ]),
              if (settingsPage == 0) ...[
              _section('Gateways (lines)'),
              GlassCard(margin: EdgeInsets.zero, child: Column(children: [
                if (gateways.isEmpty)
                  const ListTile(title: Text(
                      'No gateway stored yet — pair below and it becomes Gateway 1.',
                      style: TextStyle(color: dim))),
                for (final g in gateways)
                  ListTile(
                    dense: true,
                    leading: Icon(
                        g.id == (activeGw?.id ?? '')
                            ? Icons.radio_button_checked
                            : Icons.radio_button_unchecked,
                        color: g.id == (activeGw?.id ?? '') ? green : dim),
                    title: Text(g.name,
                        style: TextStyle(
                            color: ink,
                            fontWeight: g.id == (activeGw?.id ?? '')
                                ? FontWeight.w700 : FontWeight.w400)),
                    subtitle: Text(
                        '${g.code.isEmpty ? 'not paired' : g.code}'
                        '${g.host.isNotEmpty ? ' · ${g.host}' : ''}'
                        ' · ${g.secret.isNotEmpty ? 'QR-secret' : 'code-only'}'
                        '${g.id == (activeGw?.id ?? '') ? ' · ACTIVE line' : ''}',
                        style: const TextStyle(color: dim)),
                    trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                      if (g.id != (activeGw?.id ?? ''))
                        TextButton(
                            onPressed: () async {
                              if (hapticsOn) HapticFeedback.lightImpact();
                              await relay.switchGateway(g.id);
                              if (mounted) setState(() {});
                            },
                            child: const Text('Switch',
                                style: TextStyle(color: teal))),
                      IconButton(
                          icon: const Icon(Icons.edit_outlined,
                              color: dim, size: 18),
                          tooltip: 'Rename gateway',
                          onPressed: () async {
                            final ctrl = TextEditingController(text: g.name);
                            final name = await showDialog<String>(
                                context: context,
                                builder: (ctx) => AlertDialog(
                                      backgroundColor: graphiteCard,
                                      title: const Text('Gateway name',
                                          style: TextStyle(color: ink)),
                                      content: TextField(controller: ctrl,
                                          style: const TextStyle(color: ink),
                                          decoration: const InputDecoration(
                                              hintText: 'e.g. Shop SIM')),
                                      actions: [
                                        TextButton(
                                            onPressed: () =>
                                                Navigator.pop(ctx),
                                            child: const Text('Cancel')),
                                        TextButton(
                                            onPressed: () => Navigator.pop(
                                                ctx, ctrl.text.trim()),
                                            child: const Text('Save')),
                                      ],
                                    ));
                            if (name != null && name.isNotEmpty) {
                              g.name = name;
                              await p.setString(
                                  'gateways', encodeGateways(gateways));
                              relay.gatewayName =
                                  activeGateway(gateways, activeId)?.name ?? '';
                              if (mounted) setState(() {});
                            }
                          }),
                      if (gateways.length > 1 &&
                          g.id != (activeGw?.id ?? ''))
                        IconButton(
                            icon: const Icon(Icons.delete_outline,
                                color: red, size: 18),
                            tooltip: 'Remove gateway',
                            onPressed: () async {
                              gateways.removeWhere((x) => x.id == g.id);
                              await p.setString(
                                  'gateways', encodeGateways(gateways));
                              relay.gatewayCount = gateways.length;
                              relay.diag('Removed gateway ${g.name}');
                              if (mounted) setState(() {});
                            }),
                    ]),
                    onTap: g.id == (activeGw?.id ?? '')
                        ? null
                        : () async {
                            await relay.switchGateway(g.id);
                            if (mounted) setState(() {});
                          },
                  ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                              foregroundColor: platinum,
                              side: const BorderSide(color: cardBorderHi)),
                          icon: const Icon(Icons.add, size: 18),
                          label: const Text('Add gateway (second line)'),
                          onPressed: () async {
                            final ctrl = TextEditingController(
                                text: 'Gateway ${gateways.length + 1}');
                            final name = await showDialog<String>(
                                context: context,
                                builder: (ctx) => AlertDialog(
                                      backgroundColor: graphiteCard,
                                      title: const Text('New gateway name',
                                          style: TextStyle(color: ink)),
                                      content: TextField(controller: ctrl,
                                          style: const TextStyle(color: ink),
                                          decoration: const InputDecoration(
                                              hintText: 'e.g. Shop SIM')),
                                      actions: [
                                        TextButton(
                                            onPressed: () =>
                                                Navigator.pop(ctx),
                                            child: const Text('Cancel')),
                                        TextButton(
                                            onPressed: () => Navigator.pop(
                                                ctx, ctrl.text.trim()),
                                            child: const Text('Add + switch')),
                                      ],
                                    ));
                            if (name == null || name.isEmpty) return;
                            final g = GatewayProfile(
                                id: 'gw-${DateTime.now().millisecondsSinceEpoch}',
                                name: name,
                                relayUrl: Relay.defaultRelayUrl);
                            gateways.add(g);
                            await p.setString(
                                'gateways', encodeGateways(gateways));
                            await relay.switchGateway(g.id);
                            if (mounted) setState(() {});
                          }),
                        const Padding(
                          padding: EdgeInsets.only(top: 10),
                          child: Text(
                              'One line is active at a time. Switching '
                              'reconnects with that gateway\'s own pairing '
                              'secret and clears the old line\'s contacts, '
                              'SMS and call state. Pair the new line below '
                              '(scan its QR) after switching to it. The '
                              'floating pill also has a switch button when '
                              'more than one gateway is stored.',
                              style: TextStyle(color: dim, fontSize: 12)),
                        ),
                      ]),
                ),
              ])),
              const SizedBox(height: 20),
              ],
              if (settingsPage == 1) ...[
              _section('Pairing'),
              GlassCard(margin: EdgeInsets.zero, child: Padding(
                padding: const EdgeInsets.all(16), child: Column(children: [
                  field(devName, 'This device name (e.g. iPhone XS)'),
                  field(code, 'Pairing code (from gateway)'),
                  field(host, 'Gateway local IP (same Wi-Fi mode)'),
                  field(relayUrl, 'Internet relay URL (wss://…)'),
                  SegmentedButton<String>(
                    style: SegmentedButton.styleFrom(
                        backgroundColor: graphiteCard.withOpacity(0.65),
                        foregroundColor: dim, selectedForegroundColor: bg,
                        selectedBackgroundColor: platinum,
                        side: const BorderSide(color: cardBorder)),
                    segments: const [
                      ButtonSegment(value: 'auto', label: Text('Auto')),
                      ButtonSegment(value: 'local', label: Text('Same Wi-Fi')),
                      ButtonSegment(value: 'internet', label: Text('Internet')),
                    ],
                    selected: {mode},
                    onSelectionChanged: (s) => setSheet(() => mode = s.first),
                  ),
                  const Padding(padding: EdgeInsets.only(top: 10),
                      child: Text('Auto tries Same Wi-Fi first, then falls back to the '
                          'internet relay by itself. The status pill shows which path is active.',
                          style: TextStyle(color: dim, fontSize: 12))),
                  const SizedBox(height: 14),
                  SizedBox(width: double.infinity, child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(foregroundColor: platinum,
                        side: const BorderSide(color: cardBorderHi),
                        padding: const EdgeInsets.symmetric(vertical: 13),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14))),
                    icon: const Icon(Icons.qr_code_scanner),
                    label: const Text('Scan to pair (gateway QR)',
                        style: TextStyle(fontWeight: FontWeight.w700)),
                    onPressed: () async {
                      String? scanned;
                      try {
                        scanned = await Relay.audioChannel
                            .invokeMethod<String>('scan_qr');
                      } on PlatformException catch (e) {
                        if (!mounted) return;
                        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                            content: Text(e.code == 'CAMERA_DENIED'
                                ? 'Camera permission denied. Allow camera for SIM Relay in iPhone Settings, or type the code manually below.'
                                : 'Scanner unavailable: ${e.message ?? e.code}')));
                        return;
                      } catch (_) {
                        if (!mounted) return;
                        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                            content: Text('Scanner unavailable on this device. Type the code manually below.')));
                        return;
                      }
                      if (scanned == null || scanned.isEmpty) return; // cancelled
                      final q = parsePairingQr(scanned);
                      if (q == null) {
                        if (!mounted) return;
                        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                            content: Text('That is not a SIM Relay pairing QR. Scan the QR on the gateway screen.')));
                        return;
                      }
                      setSheet(() {
                        code.text = q['code']!;
                        if (q['host']!.isNotEmpty) host.text = q['host']!;
                        if (q['relay']!.isNotEmpty) relayUrl.text = q['relay']!;
                        mode = 'auto';
                      });
                      // Pair into the ACTIVE gateway profile (v1.6.0);
                      // the QR secret makes encryption strong.
                      await saveActiveGatewayPairing(p,
                          code: code.text, host: host.text,
                          relayUrl: relayUrl.text, mode: 'auto',
                          secret: q['secret']);
                      relay.diag('Paired by QR scan into ${relay.gatewayName} — connecting (auto)');
                      relay.connect();
                      if (!mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                          content: Text('Pairing filled from QR — connecting…')));
                    })),
                  const SizedBox(height: 14),
                  const Align(alignment: Alignment.centerLeft,
                      child: Text('Paste pairing from iPhone 7 gateway',
                          style: TextStyle(color: ink, fontWeight: FontWeight.w700))),
                  const Padding(padding: EdgeInsets.only(top: 4, bottom: 8),
                      child: Text('On the iPhone 7 tap Copy Pairing Payload, send it to this iPhone, paste it here. It fills everything and connects by itself.',
                          style: TextStyle(color: dim, fontSize: 12))),
                  TextField(controller: pasteCtrl, minLines: 2, maxLines: 4,
                      style: const TextStyle(color: ink, fontSize: 12),
                      decoration: const InputDecoration(
                          labelText: 'Pairing payload (simrelay://pair?...)',
                          hintText: 'Paste here')),
                  const SizedBox(height: 10),
                  SizedBox(width: double.infinity, child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(foregroundColor: platinum,
                        side: const BorderSide(color: cardBorderHi),
                        padding: const EdgeInsets.symmetric(vertical: 13),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14))),
                    icon: const Icon(Icons.content_paste),
                    label: const Text('Paste & connect',
                        style: TextStyle(fontWeight: FontWeight.w700)),
                    onPressed: () async {
                      var text = pasteCtrl.text.trim();
                      if (text.isEmpty) {
                        final clip = await Clipboard.getData('text/plain');
                        text = (clip?.text ?? '').trim();
                        if (text.isNotEmpty) pasteCtrl.text = text;
                      }
                      final start = text.indexOf('simrelay://pair?');
                      if (start > 0) text = text.substring(start);
                      text = text.split(RegExp(r'\s')).first;
                      final q = parsePairingQr(text);
                      if (q == null) {
                        if (!mounted) return;
                        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                            content: Text('That paste is not a pairing payload. On the iPhone 7 tap Copy Pairing Payload and paste the whole simrelay://pair?... text.')));
                        return;
                      }
                      setSheet(() {
                        code.text = q['code']!;
                        if (q['host']!.isNotEmpty) host.text = q['host']!;
                        if (q['relay']!.isNotEmpty) relayUrl.text = q['relay']!;
                        mode = 'auto';
                      });
                      // Paste = iPhone 7 gateway: create/select its own
                      // profile, never overwrite the S8 profile.
                      var gws = decodeGateways(p.getString('gateways'));
                      GatewayProfile? target;
                      for (final g in gws) {
                        if (g.code == q['code'] || g.name == 'iPhone 7') { target = g; break; }
                      }
                      if (target == null) {
                        target = GatewayProfile(
                            id: 'gw-${DateTime.now().millisecondsSinceEpoch}',
                            name: 'iPhone 7',
                            relayUrl: Relay.defaultRelayUrl);
                        gws.add(target);
                      }
                      target.name = 'iPhone 7';
                      await p.setString('gateways', encodeGateways(gws));
                      await p.setString('activeGatewayId', target.id);
                      relay.gatewayName = 'iPhone 7';
                      relay.gatewayCount = gws.length;
                      await saveActiveGatewayPairing(p,
                          code: code.text, host: host.text,
                          relayUrl: relayUrl.text, mode: 'auto',
                          secret: q['secret']);
                      relay.diag('Switched active gateway to iPhone 7 by pasted payload - connecting (auto)');
                      relay.connect();
                      if (mounted) setState(() {});
                      if (!mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                          content: Text('Switched to iPhone 7 gateway - connecting...')));
                    })),
                  const SizedBox(height: 12),
                  SizedBox(width: double.infinity, child: FilledButton(
                    style: FilledButton.styleFrom(backgroundColor: platinum,
                        foregroundColor: bg,
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14))),
                    onPressed: () async {
                      final newCode = code.text.trim().toUpperCase();
                      final codeChanged =
                          newCode != (activeGw?.code ?? p.getString('code') ?? '');
                      // New code typed manually: old QR secret no longer
                      // matches — code-only pairing until QR re-scan.
                      await saveActiveGatewayPairing(p,
                          code: newCode, host: host.text,
                          relayUrl: relayUrl.text, mode: mode,
                          clearSecret: codeChanged);
                      await p.setString('deviceName', devName.text.trim().isEmpty ? 'iPhone' : devName.text.trim());
                      await p.setBool('keepalive', keepalive);
                      if (keepalive) { relay.startKeepalive(); } else { relay.stopKeepalive(); }
                      relay.connect();
                    }, child: const Text('Save + connect',
                        style: TextStyle(fontWeight: FontWeight.w800)))),
                ]))),
              const SizedBox(height: 20),
              ],
              if (settingsPage == 4) ...[
              _section('Background'),
              GlassCard(margin: EdgeInsets.zero, child: SwitchListTile(
                activeColor: green,
                title: const Text('Background keepalive', style: TextStyle(color: ink)),
                subtitle: const Text('Stay connected for incoming calls/SMS while backgrounded. '
                    'Uses some battery. Do not force-quit the app — if iOS kills it, alerts resume on reopen.',
                    style: TextStyle(color: dim)),
                value: keepalive,
                onChanged: (v) => setSheet(() => keepalive = v),
              )),
              const SizedBox(height: 20),
              ],
              if (settingsPage == 4) ...[
              _section('Alerts (this iPhone)'),
              GlassCard(margin: EdgeInsets.zero, child: Column(children: [
                ListTile(
                  dense: true,
                  title: const Text('Incoming ring',
                      style: TextStyle(color: ink)),
                  subtitle: Wrap(spacing: 6, children: [
                    for (final (value, label) in [
                      ('sound_vibrate', 'Sound + vibrate'),
                      ('vibrate', 'Vibrate only'),
                      ('silent', 'Silent'),
                    ])
                      ChoiceChip(
                        label: Text(label),
                        selected: ringMode == value,
                        onSelected: (_) async {
                          setState(() => ringMode = value);
                          relay.ringMode = value;
                          await p.setString('ringMode', value);
                          if (value != 'silent' && hapticsOn) {
                            HapticFeedback.vibrate();
                          }
                        }),
                  ]),
                ),
                SwitchListTile(
                  activeColor: green,
                  title: const Text('Haptics',
                      style: TextStyle(color: ink)),
                  subtitle: const Text(
                      'Keypad, call buttons, tabs and line switching.',
                      style: TextStyle(color: dim)),
                  value: hapticsOn,
                  onChanged: (v) async {
                    setState(() => hapticsOn = v);
                    relay.hapticsOn = v;
                    await p.setBool('haptics', v);
                    if (v) HapticFeedback.lightImpact();
                  },
                ),
              ])),
              const SizedBox(height: 20),
              ],
              if (settingsPage == 1) ...[
              _section('Connected devices'),
              GlassCard(margin: EdgeInsets.zero, child: Column(children: [
                if (relay.devices.isEmpty)
                  const ListTile(title: Text('No devices reported yet — connect first.',
                      style: TextStyle(color: dim))),
                ...relay.devices.map((d) {
                  final m = d as Map;
                  final mine = '${m['id']}' == relay.deviceId;
                  return ListTile(
                    dense: true,
                    leading: Icon(Icons.circle, size: 12,
                        color: m['online'] == true ? green : dim2),
                    title: Text('${m['name']}${mine ? ' (this device)' : ''}',
                        style: const TextStyle(color: ink)),
                    subtitle: Text('${m['transport']} · ${m['online'] == true ? 'online' : 'offline'}'
                        '${relay.revoked.contains('${m['id']}') ? ' · REVOKED' : ''}',
                        style: const TextStyle(color: dim)),
                    trailing: mine
                        ? null
                        : TextButton(
                            onPressed: () => relay.send({
                              'type': relay.revoked.contains('${m['id']}')
                                  ? 'unrevoke_device'
                                  : 'revoke_device',
                              'id': '${m['id']}',
                            }),
                            child: Text(
                                relay.revoked.contains('${m['id']}')
                                    ? 'Un-revoke'
                                    : 'Revoke',
                                style: TextStyle(
                                    color: relay.revoked.contains('${m['id']}')
                                        ? green
                                        : red))),
                  );
                }),
              ])),
              const SizedBox(height: 20),
              ],
              if (settingsPage == 1) ...[
              _section('Gateway health (${relay.gwLabel})'),
              GlassCard(margin: EdgeInsets.zero, child: Column(children: [
                ListTile(dense: true,
                  leading: Icon(relay.charging ? Icons.battery_charging_full
                      : Icons.battery_std,
                      color: relay.battery >= 0 && relay.battery < 20 && !relay.charging
                          ? red : green),
                  title: Text(relay.battery < 0 ? 'Battery: —'
                      : 'Battery: ${relay.battery}%${relay.charging ? ' · charging' : ''}',
                      style: const TextStyle(color: ink)),
                  subtitle: Text(
                      'Signal: ${relay.signalLevel < 0 ? '—' : '${relay.signalLevel}/4'}'
                      '${relay.sim.isNotEmpty ? ' · ${relay.sim}' : ''}',
                      style: const TextStyle(color: dim))),
                ListTile(dense: true,
                  leading: Icon(Icons.link,
                      color: relay.authed ? green : red),
                  title: Text(relay.authed
                      ? 'Connected · ${relay.activePath}'
                          '${relay.rttMs != null ? ' · ${relay.rttMs} ms' : ''}'
                      : 'Not connected',
                      style: const TextStyle(color: ink)),
                  subtitle: Text(relay.callControlsLocked == true
                      ? '${relay.gwLabel} call controls LOCKED (PIN) — iPhone has full control'
                      : '${relay.gwLabel} call controls unlocked/off',
                      style: const TextStyle(color: dim))),
              ])),
              const SizedBox(height: 20),
              ],
              if (settingsPage == 2) ...[
              _section('Blocked numbers'),
              GlassCard(margin: EdgeInsets.zero, child: Column(children: [
                if (relay.blocked.isEmpty)
                  const ListTile(title: Text('No blocked numbers. Block from Recents or an incoming call.',
                      style: TextStyle(color: dim))),
                ...relay.blocked.map((b) => ListTile(
                      dense: true,
                      leading: const Icon(Icons.block, color: red, size: 20),
                      title: Text('$b', style: const TextStyle(color: ink)),
                      trailing: TextButton(
                          onPressed: () => relay.send(
                              {'type': 'unblock_number', 'number': '$b'}),
                          child: const Text('Unblock',
                              style: TextStyle(color: teal))),
                    )),
              ])),
              const SizedBox(height: 20),
              ],
              if (settingsPage == 1) ...[
              _section('Gateway pickup — how ${relay.gwLabel} hears the caller'),
              GlassCard(margin: EdgeInsets.zero, child: Padding(
                padding: const EdgeInsets.all(16), child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Row(children: [
                      OutlinedButton(
                          style: OutlinedButton.styleFrom(foregroundColor: platinum,
                              side: const BorderSide(color: cardBorderHi)),
                          onPressed: () => relay.send({'type': 'set_audio_mode', 'mode': 'voicecall'}),
                          child: Text(relay.gwAudioMode == 'voicecall' ? '✓ Normal — private (recommended)' : 'Normal — private (recommended)')),
                      const SizedBox(width: 12),
                      OutlinedButton(
                          style: OutlinedButton.styleFrom(foregroundColor: platinum,
                              side: const BorderSide(color: cardBorderHi)),
                          onPressed: () => relay.send({'type': 'set_audio_mode', 'mode': 'acoustic'}),
                          child: Text(relay.gwAudioMode == 'acoustic' ? '✓ Speaker pickup — NOT private' : 'Speaker pickup — NOT private')),
                    ]),
                    const Padding(padding: EdgeInsets.only(top: 14),
                        child: Text('Normal (default) is private: only the iPhone that answered/dialled hears the call, S8 speaker stays off (earpiece route). Speaker pickup is NOT private — people near the S8 can hear the conversation; use only if call audio is silent. Applies from the next call. '
                            'Incoming call alerts need the app recently opened — sideloaded apps cannot use VoIP push. '
                            'For answer/end to work, on the S8 open SIM Relay Gateway and tap "Set as default phone app".',
                            style: TextStyle(color: dim))),
                  ]))),
              const SizedBox(height: 20),
              ],
              if (settingsPage == 2) ...[
              _section('Smart rules (enforced on gateway)'),
              GlassCard(margin: EdgeInsets.zero, child: Column(children: [
                SwitchListTile(
                  activeColor: green,
                  title: const Text('Silent hours', style: TextStyle(color: ink)),
                  subtitle: Text(relay.silentNow
                      ? 'Active NOW — only VIP numbers ring this iPhone'
                      : 'Ring suppressed except VIP numbers',
                      style: const TextStyle(color: dim)),
                  value: relay.rules['silentEnabled'] == true,
                  onChanged: relay.authed
                      ? (v) => relay.updateRules({'silentEnabled': v})
                      : null,
                ),
                ListTile(dense: true,
                  title: const Text('Silent from / until',
                      style: TextStyle(color: ink)),
                  subtitle: Text(
                      '${_fmtMin((relay.rules['silentStartMin'] as num?)?.toInt() ?? 1320)}'
                      ' → ${_fmtMin((relay.rules['silentEndMin'] as num?)?.toInt() ?? 420)}',
                      style: const TextStyle(color: dim)),
                  trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                    TextButton(onPressed: () async {
                      final start = (relay.rules['silentStartMin'] as num?)?.toInt() ?? 1320;
                      final t = await showTimePicker(context: context,
                          initialTime: TimeOfDay(hour: start ~/ 60, minute: start % 60));
                      if (t != null) {
                        relay.updateRules(
                            {'silentStartMin': t.hour * 60 + t.minute});
                      }
                    }, child: const Text('From')),
                    TextButton(onPressed: () async {
                      final end = (relay.rules['silentEndMin'] as num?)?.toInt() ?? 420;
                      final t = await showTimePicker(context: context,
                          initialTime: TimeOfDay(hour: end ~/ 60, minute: end % 60));
                      if (t != null) {
                        relay.updateRules(
                            {'silentEndMin': t.hour * 60 + t.minute});
                      }
                    }, child: const Text('Until')),
                  ])),
                Padding(padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                  child: TextField(controller: _vipCtrl,
                      style: const TextStyle(color: ink),
                      decoration: const InputDecoration(
                          labelText: 'VIP numbers (always ring, comma separated)'))),
                SwitchListTile(
                  activeColor: green,
                  title: const Text('Auto-reply SMS when busy / in call',
                      style: TextStyle(color: ink)),
                  subtitle: const Text(
                      'Replies to callers + SMS senders. Never VIP, blocked or short codes.',
                      style: TextStyle(color: dim)),
                  value: relay.rules['autoReplyBusy'] == true,
                  onChanged: relay.authed
                      ? (v) => relay.updateRules({'autoReplyBusy': v})
                      : null,
                ),
                SwitchListTile(
                  activeColor: green,
                  title: const Text('Auto-reply SMS in silent hours',
                      style: TextStyle(color: ink)),
                  value: relay.rules['autoReplySilent'] == true,
                  onChanged: relay.authed
                      ? (v) => relay.updateRules({'autoReplySilent': v})
                      : null,
                ),
                Padding(padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                  child: TextField(controller: _autoReplyCtrl, maxLines: 2,
                      style: const TextStyle(color: ink),
                      decoration: const InputDecoration(
                          labelText: 'Auto-reply text',
                          hintText: 'Assalam-o-Alaikum, I am busy right now…'))),
                ListTile(dense: true,
                  title: const Text('Auto-reply cooldown per number',
                      style: TextStyle(color: ink)),
                  subtitle: Wrap(spacing: 6, children: [
                    for (final m in [5, 15, 30, 60])
                      ChoiceChip(
                        label: Text('${m}m'),
                        selected: ((relay.rules['autoReplyCooldownMin']
                                    as num?)?.toInt() ?? 30) == m,
                        onSelected: (_) => relay.updateRules(
                            {'autoReplyCooldownMin': m})),
                  ])),
                Padding(padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                  child: TextField(controller: _spamCtrl,
                      style: const TextStyle(color: ink),
                      decoration: const InputDecoration(
                          labelText: 'Spam keywords (comma separated)',
                          hintText: 'lottery, win prize, loan offer'))),
                Padding(padding: const EdgeInsets.all(16),
                  child: SizedBox(width: double.infinity,
                    child: FilledButton(
                      style: FilledButton.styleFrom(
                          backgroundColor: platinum, foregroundColor: bg),
                      onPressed: relay.authed ? () {
                        relay.updateRules({
                          'vip': _vipCtrl.text.split(',')
                              .map((e) => e.trim())
                              .where((e) => e.isNotEmpty).toList(),
                          'spamKeywords': _spamCtrl.text.split(',')
                              .map((e) => e.trim())
                              .where((e) => e.isNotEmpty).toList(),
                          'autoReplyText': _autoReplyCtrl.text.trim(),
                        });
                        ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text(
                                'Smart rules saved on gateway')));
                      } : null,
                      child: const Text('Save VIP / spam / auto-reply text',
                          style: TextStyle(fontWeight: FontWeight.w800))))),
              ])),
              const SizedBox(height: 20),
              ],
              if (settingsPage == 2) ...[
              _section('Call recording (gateway)'),
              GlassCard(margin: EdgeInsets.zero, child: Column(children: [
                SwitchListTile(
                  activeColor: red,
                  title: const Text('Record calls on the S8',
                      style: TextStyle(color: ink)),
                  subtitle: const Text(
                      'Both sides mixed to a WAV file on the gateway only. '
                      'Recording may need the other person\'s consent — check local law and tell the caller. '
                      'Share files from the gateway screen.',
                      style: TextStyle(color: dim)),
                  value: relay.recordingEnabled,
                  onChanged: relay.authed
                      ? (v) => relay.send({'type': 'set_recording', 'enabled': v})
                      : null,
                ),
                if (relay.recordings.isEmpty)
                  const ListTile(dense: true,
                      title: Text('No recordings on gateway yet.',
                          style: TextStyle(color: dim))),
                for (final r in relay.recordings.take(5))
                  ListTile(dense: true,
                    leading: const Icon(Icons.audio_file, color: teal),
                    title: Text('${(r as Map)['name']}',
                        style: const TextStyle(color: ink, fontSize: 13)),
                    subtitle: Text(
                        '${(((r['size'] as num?) ?? 0) / 1024).toStringAsFixed(0)} KB · share from S8',
                        style: const TextStyle(color: dim))),
              ])),
              const SizedBox(height: 20),
              ],
              if (settingsPage == 2) ...[
              _section('SIM slots (dual-SIM gateway)'),
              GlassCard(margin: EdgeInsets.zero, child: Column(children: [
                if (relay.simSlots.isEmpty)
                  const ListTile(dense: true,
                      title: Text('No SIM slots reported — connect, and grant phone permission on the S8.',
                          style: TextStyle(color: dim))),
                ListTile(dense: true,
                  leading: Icon(relay.selectedSubId == -1
                      ? Icons.radio_button_checked
                      : Icons.radio_button_unchecked,
                      color: relay.selectedSubId == -1 ? green : dim),
                  title: const Text('Default SIM', style: TextStyle(color: ink)),
                  onTap: () => relay.send(
                      {'type': 'set_sim_slot', 'subId': -1})),
                for (final s in relay.simSlots)
                  ListTile(dense: true,
                    leading: Icon(
                        relay.selectedSubId == (s as Map)['subId']
                            ? Icons.radio_button_checked
                            : Icons.radio_button_unchecked,
                        color: relay.selectedSubId == s['subId']
                            ? green : dim),
                    title: Text(
                        'SIM ${s['slot']}: ${s['carrier']}'
                        '${(s['number'] ?? '').toString().isNotEmpty ? ' · ${s['number']}' : ''}',
                        style: const TextStyle(color: ink)),
                    subtitle: Text('${s['displayName']}',
                        style: const TextStyle(color: dim)),
                    onTap: () => relay.send({'type': 'set_sim_slot',
                        'subId': (s['subId'] as num).toInt()})),
                const ListTile(dense: true,
                    subtitle: Text(
                        'Selection applies to outgoing calls/SMS where Android exposes the SIM account; otherwise the default SIM is used and the gateway log says so.',
                        style: TextStyle(color: dim))),
              ])),
              const SizedBox(height: 20),
              ],
              if (settingsPage == 4) ...[
              _section('Messages + keypad (this iPhone)'),
              GlassCard(margin: EdgeInsets.zero, child: Column(children: [
                SwitchListTile(
                  activeColor: green,
                  title: const Text('Auto-copy OTP codes',
                      style: TextStyle(color: ink)),
                  subtitle: const Text(
                      'Incoming OTP is copied to the clipboard automatically.',
                      style: TextStyle(color: dim)),
                  value: otpAutoCopy,
                  onChanged: (v) async {
                    setState(() => otpAutoCopy = v);
                    relay.otpAutoCopy = v;
                    await _saveLocal();
                  },
                ),
                if (speedDial.isEmpty)
                  const ListTile(dense: true,
                      title: Text('Speed dial: long-press 2-9 on the keypad to assign.',
                          style: TextStyle(color: dim))),
                for (final e in speedDial.entries)
                  ListTile(dense: true,
                    leading: CircleAvatar(
                        backgroundColor: const Color(0x14EDEDEA),
                        child: Text(e.key,
                            style: const TextStyle(color: teal,
                                fontWeight: FontWeight.w800))),
                    title: Text(e.value.split('|').first.isEmpty
                        ? e.value.split('|').last
                        : e.value.split('|').first,
                        style: const TextStyle(color: ink)),
                    subtitle: Text(e.value.split('|').last,
                        style: const TextStyle(color: dim)),
                    trailing: IconButton(
                        icon: const Icon(Icons.close, color: dim, size: 18),
                        onPressed: () async {
                          setState(() => speedDial.remove(e.key));
                          await _saveLocal();
                        })),
              ])),
              const SizedBox(height: 20),
              ],
              if (settingsPage == 0) ...[
              _section('Health checklist'),
              GlassCard(margin: EdgeInsets.zero, child: Column(children: [
                _healthRow('Encrypted connection (AES-GCM)',
                    relay.authed,
                    relay.strongPairing
                        ? 'QR-secret pairing'
                        : 'Code-only pairing — scan gateway QR for strong encryption'),
                _healthRow('Path', relay.authed,
                    relay.authed ? relay.activePath : relay.status),
                _healthRow('Gateway is default phone app',
                    relay.health['defaultDialer'] == true,
                    'Needed on S8 for answer/end'),
                _healthRow('Answer permission (S8)',
                    relay.health['answerPermission'] == true, ''),
                _healthRow('Phone-state permission (S8)',
                    relay.health['permPhoneState'] == true,
                    'Incoming-call detection'),
                _healthRow('SMS / contacts / call-log / mic (S8)',
                    relay.health['permSms'] == true &&
                        relay.health['permContacts'] == true &&
                        relay.health['permCallLog'] == true &&
                        relay.health['permMic'] == true,
                    ''),
                _healthRow('Battery exemption (S8)',
                    relay.health['batteryExempt'] == true,
                    'Stops Samsung killing the gateway'),
                _healthRow('Background keepalive (this iPhone)', keepalive,
                    'Off = no incoming alerts while backgrounded'),
                _healthRow('Incoming detection (listener + telecom)',
                    relay.health['detectionListener'] == true &&
                        relay.health['detectionTelecom'] == true,
                    ''),
                _healthRow('Internet relay (gateway side)',
                    relay.health['relayConnected'] == true, ''),
              ])),
              const SizedBox(height: 20),
              ],
              if (settingsPage == 1) ...[
              _section('Call audio'),
              GlassCard(margin: EdgeInsets.zero, child: Column(children: [
                SwitchListTile(
                  activeColor: green,
                  title: const Text('Speaker by default on this iPhone (default: OFF = earpiece)',
                      style: TextStyle(color: ink)),
                  subtitle: const Text(
                      'Off = calls start on the earpiece. On = calls '
                      'start on loudspeaker. The in-call Speaker/Earpiece '
                      'button changes this call only. '
                      'Bluetooth/headphones still win when connected.',
                      style: TextStyle(color: dim)),
                  value: speaker,
                  onChanged: (v) => _setSpeaker(v, persist: true),
                ),
                ListTile(
                  title: const Text('Doctor (Find Culprit) — why is voice silent?', style: TextStyle(color: ink)),
                  subtitle: Text(relay.doctorVerdict.isEmpty
                      ? 'One tap checks link, owner, downlink, uplink and asks the gateway for its Doctor. Best tapped DURING a silent call.'
                      : relay.doctorVerdict, style: const TextStyle(color: dim)),
                  trailing: const Icon(Icons.medical_services_outlined, color: green),
                  onTap: () {
                    final verdict = relay.runDoctor();
                    showDialog<void>(context: context, builder: (_) => AlertDialog(
                      backgroundColor: graphiteCard,
                      title: const Text('Doctor verdict', style: TextStyle(color: ink)),
                      content: SingleChildScrollView(child: Text(verdict, style: const TextStyle(color: dim, fontSize: 13))),
                      actions: [
                        TextButton(onPressed: () async { await Clipboard.setData(ClipboardData(text: verdict)); }, child: const Text('Copy')),
                        TextButton(onPressed: () => Navigator.pop(context), child: const Text('OK')),
                      ],
                    ));
                  },
                ),
                ListTile(
                  title: const Text('Voice diagnosis (easy) — tap, then speak when asked', style: TextStyle(color: ink)),
                  subtitle: Text(relay.voiceDiagRunning ? 'Running: tone, loopback, mic (speak!)…' : relay.voiceVerdict.isEmpty ? 'One tap checks tone, loopback, mic, down/up, peak and route, then gives a plain verdict.' : relay.voiceVerdict, style: const TextStyle(color: dim)),
                  trailing: const Icon(Icons.fact_check_outlined, color: green),
                  onTap: relay.voiceDiagRunning ? null : () async {
                    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Voice diagnosis running — speak during step 3')));
                    final verdict = await relay.runVoiceDiagnosis();
                    if (!mounted) return;
                    showDialog<void>(context: context, builder: (_) => AlertDialog(
                      backgroundColor: graphiteCard,
                      title: const Text('Voice verdict', style: TextStyle(color: ink)),
                      content: SingleChildScrollView(child: Text(verdict, style: const TextStyle(color: dim, fontSize: 13))),
                      actions: [
                        TextButton(onPressed: () async { await Clipboard.setData(ClipboardData(text: verdict)); }, child: const Text('Copy')),
                        TextButton(onPressed: () => Navigator.pop(context), child: const Text('OK')),
                      ],
                    ));
                  },
                ),
                ListTile(
                  title: const Text('Voice test: hear tone from gateway', style: TextStyle(color: ink)),
                  subtitle: const Text('Gateway sends a 2s tone. Hear it = downlink + earpiece/speaker route OK.', style: TextStyle(color: dim)),
                  trailing: const Icon(Icons.volume_up, color: green),
                  onTap: () => relay.hearTone(),
                ),
                ListTile(
                  title: const Text('Voice test: send tone, hear it back (loopback)', style: TextStyle(color: ink)),
                  subtitle: const Text('Sends a 2s tone up; gateway echoes it back. Hear it = uplink + downlink OK.', style: TextStyle(color: dim)),
                  trailing: const Icon(Icons.loop, color: green),
                  onTap: () => relay.sendTestToneLoopback(),
                ),
              ])),
              const SizedBox(height: 20),
              ],
              if (settingsPage == 4) ...[
              _section('Security'),
              GlassCard(margin: EdgeInsets.zero, child: Column(children: [
                SwitchListTile(
                  activeColor: green,
                  title: const Text('Face / Touch ID for Settings',
                      style: TextStyle(color: ink)),
                  subtitle: const Text(
                      'Ask for Face ID, Touch ID or passcode each time '
                      'Settings is opened. Calls and SMS stay one tap away.',
                      style: TextStyle(color: dim)),
                  value: biometricLock,
                  onChanged: (v) async {
                    if (v) {
                      // Prove it works before locking Settings behind it.
                      String result;
                      try {
                        result = await Relay.audioChannel
                                .invokeMethod<String>('biometric_auth') ??
                            'unavailable';
                      } catch (e) {
                        result = 'unavailable:$e';
                      }
                      if (result != 'ok') {
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text(result
                                      .startsWith('unavailable')
                                  ? 'Face/Touch ID unavailable on this device — lock not enabled.'
                                  : 'Unlock not completed — lock not enabled.')));
                        }
                        return;
                      }
                    }
                    await p.setBool('biometricSettings', v);
                    if (mounted) {
                      setState(() {
                        biometricLock = v;
                        settingsUnlocked = true;
                        _authPrompted = false;
                      });
                    }
                    relay.diag('Biometric Settings lock ${v ? 'ON' : 'OFF'}');
                  },
                ),
                SwitchListTile(
                  activeColor: green,
                  title: const Text('Lock call controls on S8',
                      style: TextStyle(color: ink)),
                  subtitle: Text(
                      relay.callControlsLocked == true
                          ? 'Locked now — nobody at the S8 can answer/end. This iPhone keeps full control.'
                          : 'Unlocked/off — Answer/End available on the S8.',
                      style: const TextStyle(color: dim)),
                  value: relay.lockEnabled,
                  onChanged: relay.authed
                      ? (v) => relay.send(
                          {'type': 'set_lock', 'enabled': v})
                      : null,
                ),
                const ListTile(
                  dense: true,
                  leading: Icon(Icons.lock_outline, color: teal),
                  title: Text('Calls, SMS and audio are end-to-end encrypted',
                      style: TextStyle(color: ink)),
                  subtitle: Text(
                      'The internet relay only forwards ciphertext. '
                      'Rotate the pairing code on the S8 to cut off all phones; '
                      'revoke a lost phone in Connected devices above.',
                      style: TextStyle(color: dim)),
                ),
              ])),
              const SizedBox(height: 20),
              ],
              if (settingsPage == 4) ...[
              _section('About'),
              GlassCard(margin: EdgeInsets.zero, child: Column(children: [
                const ListTile(
                  dense: true,
                  leading: Icon(Icons.sim_card_outlined, color: teal),
                  title: Text('SIM Relay v$appVersion',
                      style: TextStyle(color: ink)),
                  subtitle: Text(
                      'Protocol v2 end-to-end encryption (AES-256-GCM). '
                      'Web client (browser handset): $webClientUrl',
                      style: TextStyle(color: dim)),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                              foregroundColor: platinum,
                              side: const BorderSide(color: cardBorderHi)),
                          icon: const Icon(Icons.system_update_outlined,
                              size: 18),
                          label: Text(checkingUpdate
                              ? 'Checking…'
                              : 'Check for updates'),
                          onPressed: checkingUpdate ? null : checkForUpdate),
                        if (updateStatus.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 10),
                            child: Text(updateStatus,
                                style: const TextStyle(
                                    color: dim, fontSize: 12)),
                          ),
                        const Padding(
                          padding: EdgeInsets.only(top: 10),
                          child: Text(
                              'Limits: force-quitting this app stops '
                              'incoming rings (VoIP push needs a paid Apple '
                              'developer account); USSD/emergency do not '
                              'relay; one gateway line is active at a time.',
                              style: TextStyle(color: dim, fontSize: 12)),
                        ),
                      ]),
                ),
              ])),
              const SizedBox(height: 20),
              ],
              if (settingsPage == 3) ...[
              _section('Audit log'),
              GlassCard(margin: EdgeInsets.zero, child: Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                    relay.auditLog.isEmpty
                        ? 'No audit events yet — pair, revoke, lock, answer and end events appear here.'
                        : relay.auditLog.join('\n'),
                    style: const TextStyle(color: dim, fontSize: 12)),
              )),
              const SizedBox(height: 20),
              ],
              if (settingsPage == 3) ...[
              _section('Diagnostics log'),
              GlassCard(margin: EdgeInsets.zero, child: Padding(
                padding: const EdgeInsets.all(16), child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start, children: [
                    if (relay.log.isEmpty)
                      const Text('No events yet.', style: TextStyle(color: dim)),
                    ...relay.log.map((e) => Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Text(e, style: const TextStyle(color: dim, fontSize: 12)))),
                    const SizedBox(height: 12),
                    Row(children: [
                      OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(foregroundColor: platinum,
                              side: const BorderSide(color: cardBorderHi)),
                          icon: const Icon(Icons.share, size: 18),
                          label: const Text('Share diagnostics'),
                          onPressed: () async {
                            relay.send({'type': 'get_diagnostics'});
                            await Future<void>.delayed(
                                const Duration(milliseconds: 600));
                            final text = relay.diagnosticsExport();
                            try {
                              await Relay.audioChannel
                                  .invokeMethod('share_text', text);
                            } catch (_) {
                              await Clipboard.setData(
                                  ClipboardData(text: text));
                              if (mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(content: Text(
                                        'Diagnostics copied to clipboard')));
                              }
                            }
                          }),
                      const SizedBox(width: 12),
                      OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(foregroundColor: platinum,
                              side: const BorderSide(color: cardBorderHi)),
                          icon: const Icon(Icons.copy, size: 18),
                          label: const Text('Copy'),
                          onPressed: () async {
                            await Clipboard.setData(ClipboardData(
                                text: relay.diagnosticsExport()));
                            if (mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(content: Text(
                                      'Diagnostics copied')));
                            }
                          }),
                    ]),
                  ]))),
              ],
            ]));
      });
}
