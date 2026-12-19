import 'dart:async';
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

// Noir Graphite tokens — same values as SSmart POS GraphiteTheme.
const bg = Color(0xFF070708); // screenBase
const graphiteCard = Color(0xFF17171A), graphiteCardEnd = Color(0xFF101012);
const card = graphiteCard;
const platinum = Color(0xFFEDEDEA), ink = Color(0xFFF5F5F4);
const dim = Color(0xFF8E8E93), dim2 = Color(0xFF6E6E72);
const cardBorder = Color(0x14FFFFFF), cardBorderHi = Color(0x28FFFFFF);
const green = Color(0xFF3CDC78), red = Color(0xFFFF5A5A), teal = Color(0xFF2DD4BF);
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
  const Frosted({super.key, required this.child});
  @override
  Widget build(BuildContext context) => ClipRect(child: BackdropFilter(
      filter: ui.ImageFilter.blur(sigmaX: 12, sigmaY: 12),
      child: Container(color: graphiteCard.withOpacity(floatingAlpha), child: child)));
}


void main() => runApp(const App());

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
  WebSocketChannel? ch;
  bool connected = false, authed = false;
  String status = 'Not connected', sim = '';
  String callState = 'idle', callNumber = '', callName = '';
  String deviceId = '', deviceName = 'iPhone', callOwnerId = '', callOwnerName = '';
  List<dynamic> devices = <dynamic>[];
  bool? defaultDialer;
  bool? callControlsLocked;
  bool get isCallOwner => callOwnerId.isEmpty || callOwnerId == deviceId;
  List<dynamic> contacts = <dynamic>[], callLog = <dynamic>[], sms = <dynamic>[];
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
          iOS: DarwinInitializationSettings()));
      await _notif.resolvePlatformSpecificImplementation<
          IOSFlutterLocalNotificationsPlugin>()?.requestPermissions(alert: true, badge: true, sound: true);
      diag('Notifications ready');
    } catch (e) {
      diag('Notifications unavailable: $e');
    }
  }

  Future<void> notify(String title, String body) async {
    try {
      await _notif.show(
          DateTime.now().millisecondsSinceEpoch ~/ 1000, title, body,
          const NotificationDetails(iOS: DarwinNotificationDetails()));
    } catch (e) {
      diag('Notification failed: $e');
    }
  }

  Future<void> connect() async {
   try {
    final p = await SharedPreferences.getInstance();
    final code = (p.getString('code') ?? '').trim().toUpperCase();
    final host = (p.getString('host') ?? '').trim();
    final relayUrl = (p.getString('relayUrl') ?? '').trim();
    final mode = p.getString('mode') ?? 'local';
    deviceId = p.getString('deviceId') ?? '';
    if (deviceId.isEmpty) {
      deviceId = 'dev-${DateTime.now().millisecondsSinceEpoch}-${DateTime.now().microsecond}';
      await p.setString('deviceId', deviceId);
    }
    deviceName = (p.getString('deviceName') ?? 'iPhone').trim();
    if (deviceName.isEmpty) deviceName = 'iPhone';
    if (code.isEmpty) { status = 'Enter pairing code in Settings'; onChange(); return; }
    final url = mode == 'internet'
        ? '${relayUrl.replaceAll(RegExp(r'/$'), '')}/?room=$code&role=client'
        : 'ws://$host:8765';
    if (mode == 'internet' && relayUrl.isEmpty) { status = 'Enter relay URL in Settings'; onChange(); return; }
    if (mode == 'local' && host.isEmpty) { status = 'Enter S8 local IP in Settings'; onChange(); return; }
    if (p.getBool('keepalive') ?? true) {
      // Deferred + guarded: keepalive audio must never block/crash launch.
      Future<void>.delayed(const Duration(seconds: 2), startKeepalive);
    }
    try { await ch?.sink.close(); } catch (_) {}
    status = 'Connecting…'; authed = false; onChange();
    ch = WebSocketChannel.connect(Uri.parse(url));
    connected = true;
    ch!.stream.listen((data) {
      if (data is List<int>) { _playAudio(Uint8List.fromList(data)); return; }
      _onText(data as String, code, mode);
    }, onDone: () {
      connected = false; authed = false; status = 'Disconnected — retrying in 5s'; onChange();
      Timer(const Duration(seconds: 5), connect);
    }, onError: (e) {
      connected = false; status = 'Connection error'; onChange();
      Timer(const Duration(seconds: 5), connect);
    });
    if (mode == 'internet') {
      authed = true; status = 'Connected via internet relay'; onChange();
      send({'type': 'hello'}); refreshAll();
    }
    diag('Connecting: $url');
   } catch (e) {
    connected = false; authed = false;
    status = 'Connection setup failed — see Settings log';
    diag('Connect failed: $e');
    onChange();
   }
  }

  void _onText(String text, String code, String mode) {
    Map<String, dynamic> o;
    try {
      o = jsonDecode(text) as Map<String, dynamic>;
    } catch (e) {
      diag('Bad message from gateway: $e');
      return;
    }
    switch (o['type']) {
      case 'auth_challenge':
        final token = sha256.convert(utf8.encode('$code:${o['nonce']}')).toString();
        send({'type': 'auth', 'token': token});
        break;
      case 'auth_ok':
        authed = true; status = 'Connected to gateway'; diag('Connected as $deviceName'); refreshAll(); break;
      case 'auth_fail':
        status = 'Pairing failed — check code'; break;
      case 'status':
        sim = '${o['sim'] ?? ''}';
        if (o.containsKey('defaultDialer')) {
          final dd = o['defaultDialer'] == true;
          if (dd != defaultDialer) {
            defaultDialer = dd;
            diag(dd ? 'Gateway is default phone app — answer/end enabled'
                    : 'Gateway is NOT default phone app — answer/end may fail; set it on the S8');
          }
        }
        if (o.containsKey('callControlsLocked')) {
          final locked = o['callControlsLocked'] == true;
          if (locked != callControlsLocked) {
            callControlsLocked = locked;
            diag(locked
                ? 'S8 call controls LOCKED — nobody can answer/end from the gateway phone'
                : 'S8 call controls unlocked/off — Answer/End available on the gateway phone');
          }
        }
        if (o['devices'] is List) devices = o['devices'] as List;
        break;
      case 'contacts': contacts = o['items'] ?? []; break;
      case 'call_log': callLog = o['items'] ?? []; break;
      case 'sms_list': sms = o['items'] ?? []; break;
      case 'sms_in':
        sms.insert(0, {'address': o['address'], 'body': o['body'], 'date': o['date'], 'kind': 1, 'threadHead': true});
        notify('SMS ${o['name']?.toString().isNotEmpty == true ? o['name'] : o['address']}', '${o['body']}');
        break;
      case 'sms_status':
        smsStatus['${o['id']}'] = '${o['status']}'; break;
      case 'call_state':
        callState = '${o['state']}'; callNumber = '${o['number'] ?? ''}'; callName = '${o['name'] ?? ''}';
        callOwnerId = '${o['ownerId'] ?? ''}'; callOwnerName = '${o['ownerName'] ?? ''}';
        if (callState == 'ringing') notify('Incoming call', callName.isNotEmpty ? callName : callNumber);
        if (callState == 'active' && isCallOwner) startAudio();
        if (callState == 'active' && !isCallOwner) {
          callState = 'answered_elsewhere'; stopAudio();
          diag('Call answered on $callOwnerName');
        }
        if (callState == 'answered_elsewhere') stopAudio();
        if (callState == 'ended' || callState == 'missed') { stopAudio(); callOwnerId = ''; }
        if (callState == 'missed') notify('Missed call', callName.isNotEmpty ? callName : callNumber);
        break;
      case 'diag':
        diag('Gateway: ${o['message']}');
        break;
      case 'error':
        status = '${o['message']}'; diag('Gateway error: ${o['message']}'); break;
    }
    onChange();
  }

  void send(Map<String, dynamic> o) {
    o['deviceId'] = deviceId; o['deviceName'] = deviceName;
    if (['answer', 'reject', 'hangup', 'dial', 'dtmf'].contains(o['type'])) {
      diag('Sent ${o['type']}${o['number'] != null ? ' ${o['number']}' : ''}');
    }
    try { ch?.sink.add(jsonEncode(o)); } catch (_) {}
  }
  Future<void> startKeepalive() async {
    try { await audioChannel.invokeMethod('keepalive_start'); diag('Background keepalive on'); }
    catch (e) { diag('Keepalive failed: $e'); }
  }
  Future<void> stopKeepalive() async {
    try { await audioChannel.invokeMethod('keepalive_stop'); } catch (_) {}
  }
  void refreshAll() {
    send({'type': 'get_status'}); send({'type': 'get_contacts'});
    send({'type': 'get_call_log'}); send({'type': 'get_sms'});
  }
  Future<void> startAudio() async {
    try { await audioChannel.invokeMethod('start'); } catch (_) {}
    _audioSub ??= audioEvents.receiveBroadcastStream().listen((data) {
      if (data is Uint8List && isCallOwner) { try { ch?.sink.add(data); } catch (_) {} }
    });
  }
  Future<void> stopAudio() async { try { await audioChannel.invokeMethod('stop'); } catch (_) {} }
  void _playAudio(Uint8List frame) {
    if (!isCallOwner) return; // audio only on the answering device
    audioChannel.invokeMethod('play', frame).catchError((_) => null);
  }
}

class Home extends StatefulWidget {
  const Home({super.key});
  @override State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> with WidgetsBindingObserver {
  final relay = Relay();
  int tab = 2; // Keypad centre, like iOS Phone
  String dial = '', search = '';
  @override
  void initState() {
    super.initState();
    relay.onChange = () { if (mounted) setState(() {}); };
    relay.diag('App started');
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      relay.connect();
      Future<void>.delayed(const Duration(seconds: 1), relay.initNotif);
    });
  }
  @override
  void dispose() { WidgetsBinding.instance.removeObserver(this); super.dispose(); }
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !relay.connected) relay.connect();
  }

  @override
  Widget build(BuildContext context) {
    final inCall = ['ringing', 'active', 'dialing'].contains(relay.callState);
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
                  onPressed: () { relay.connect(); }),
            ])),
          // Frosted status pill — blur + transparency over the waves.
          Padding(padding: const EdgeInsets.symmetric(horizontal: 16),
            child: ClipRRect(borderRadius: BorderRadius.circular(20),
              child: Frosted(child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                decoration: BoxDecoration(borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: cardBorder)),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Icon(Icons.circle, size: 9, color: relay.authed ? green : red),
                  const SizedBox(width: 8),
                  Flexible(child: Text(
                      '${relay.status}${relay.sim.isNotEmpty ? ' · ${relay.sim}' : ''}',
                      style: const TextStyle(color: ink, fontSize: 13),
                      overflow: TextOverflow.ellipsis)),
                ]))))),
          if (relay.callState == 'answered_elsewhere')
            Padding(padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: GlassCard(margin: EdgeInsets.zero,
                child: Padding(padding: const EdgeInsets.all(12),
                  child: Text('Call answered on ${relay.callOwnerName.isEmpty ? 'another device' : relay.callOwnerName}',
                      style: const TextStyle(color: teal))))),
          Expanded(child: [recents(), contactsTab(), dialer(), messages(), settings()][tab]),
        ])),
        if (inCall) callOverlay(),
      ]),
      // iOS Phone tab order, Messages in place of Voicemail, Settings last.
      bottomNavigationBar: Frosted(child: Container(
        decoration: const BoxDecoration(border: Border(
            top: BorderSide(color: cardBorder))),
        child: SafeArea(top: false, child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceAround,
          children: [
            _tabItem(0, Icons.schedule, 'Recents'),
            _tabItem(1, Icons.person_outline, 'Contacts'),
            _tabItem(2, Icons.dialpad, 'Keypad'),
            _tabItem(3, Icons.chat_bubble_outline, 'Messages'),
            _tabItem(4, Icons.settings_outlined, 'Settings'),
          ])))),
    );
  }

  Widget _tabItem(int i, IconData icon, String label) {
    final sel = tab == i;
    return InkWell(onTap: () => setState(() => tab = i),
      child: Padding(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, size: 25, color: sel ? platinum : dim2),
          const SizedBox(height: 2),
          Text(label, style: TextStyle(fontSize: 10,
              color: sel ? platinum : dim2,
              fontWeight: sel ? FontWeight.w700 : FontWeight.w500)),
        ])));
  }

  Widget callOverlay() => Positioned.fill(child: Stack(children: [
        const Positioned.fill(child: AsciiWaves()),
        Container(color: bg.withOpacity(0.72),
          child: SafeArea(child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
            Text(relay.callState == 'ringing' ? 'Incoming call' : relay.callState,
                style: const TextStyle(color: dim, fontSize: 16)),
            const SizedBox(height: 12),
            Text(relay.callName.isNotEmpty ? relay.callName : relay.callNumber,
                style: const TextStyle(color: ink, fontSize: 36, fontWeight: FontWeight.w700)),
            Text(relay.callNumber, style: const TextStyle(color: dim, fontSize: 18)),
            const SizedBox(height: 28),
            if (relay.callState == 'active') _keypad((d) =>
                relay.send({'type': 'dtmf', 'digit': d}), size: 62),
            const SizedBox(height: 28),
            Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              if (relay.callState == 'ringing') ...[
                _roundBtn(green, Icons.call, () => relay.send({'type': 'answer'})),
                const SizedBox(width: 56),
              ],
              _roundBtn(red, Icons.call_end,
                  () => relay.send({'type': relay.callState == 'ringing' ? 'reject' : 'hangup'})),
            ]),
          ]))),
      ]));

  Widget _roundBtn(Color c, IconData icon, VoidCallback? onTap, {double size = 72}) =>
      Material(color: c, shape: const CircleBorder(),
        child: InkWell(customBorder: const CircleBorder(), onTap: onTap,
          child: SizedBox(width: size, height: size,
            child: Icon(icon, color: Colors.white, size: size * 0.44))));

  static const _letters = {'2': 'ABC', '3': 'DEF', '4': 'GHI', '5': 'JKL',
    '6': 'MNO', '7': 'PQRS', '8': 'TUV', '9': 'WXYZ', '0': '+'};

  /// iOS Phone keypad: large translucent graphite circles, digit over
  /// letters, waves showing through each key.
  Widget _keypad(void Function(String) onKey, {double size = 76}) {
    const rows = [['1', '2', '3'], ['4', '5', '6'], ['7', '8', '9'], ['*', '0', '#']];
    return Column(mainAxisSize: MainAxisSize.min, children: [
      for (final row in rows)
        Padding(padding: const EdgeInsets.only(bottom: 14),
          child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            for (final d in row) ...[
              _key(d, size, onKey),
              if (d != row.last) const SizedBox(width: 26),
            ],
          ])),
    ]);
  }

  Widget _key(String d, double size, void Function(String) onKey) => Material(
      color: Colors.transparent, shape: const CircleBorder(),
      child: InkWell(customBorder: const CircleBorder(),
        onTap: () => onKey(d),
        onLongPress: d == '0' ? () => onKey('+') : null,
        child: Container(width: size, height: size,
          decoration: BoxDecoration(shape: BoxShape.circle,
              gradient: cardGradient(), border: Border.all(color: cardBorder)),
          child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
            Text(d, style: TextStyle(color: ink, fontSize: size * 0.42,
                fontWeight: FontWeight.w500, height: 1.0)),
            if (_letters[d] != null)
              Text(_letters[d]!, style: TextStyle(color: dim,
                  fontSize: size * 0.13, letterSpacing: 2.2,
                  fontWeight: FontWeight.w600, height: 1.1)),
          ]))));

  Widget dialer() => Column(children: [
        const Spacer(),
        SizedBox(height: 52, child: Center(child: Text(dial,
            style: const TextStyle(color: ink, fontSize: 40,
                fontWeight: FontWeight.w500, letterSpacing: 1)))),
        const SizedBox(height: 18),
        _keypad((d) => setState(() => dial += d)),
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

  Widget _empty(String t) => Center(child: Padding(
      padding: const EdgeInsets.all(24),
      child: Text(t, textAlign: TextAlign.center,
          style: const TextStyle(color: dim))));

  Widget recents() {
    if (relay.callLog.isEmpty) return _empty('No recent calls yet.\nConnect to the gateway to sync.');
    return ListView.builder(padding: const EdgeInsets.symmetric(vertical: 8),
        itemCount: relay.callLog.length, itemBuilder: (_, i) {
      final e = relay.callLog[i] as Map;
      final kind = e['kind'] == 3 ? 'Missed' : e['kind'] == 2 ? 'Outgoing' : 'Incoming';
      final dt = DateTime.fromMillisecondsSinceEpoch(e['date'] as int);
      return GlassCard(child: ListTile(
        leading: Icon(e['kind'] == 3 ? Icons.call_missed : Icons.call,
            color: e['kind'] == 3 ? red : dim),
        title: Text('${(e['name'] as String?)?.isNotEmpty == true ? e['name'] : e['number']}',
            style: TextStyle(color: e['kind'] == 3 ? red : ink,
                fontWeight: FontWeight.w600)),
        subtitle: Text('$kind · ${dt.day}/${dt.month} ${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}',
            style: const TextStyle(color: dim)),
        trailing: IconButton(icon: const Icon(Icons.call, color: green),
            onPressed: () => relay.send({'type': 'dial', 'number': '${e['number']}'})),
      ));
    });
  }

  Widget messages() {
    final heads = relay.sms.where((e) => (e as Map)['threadHead'] == true).toList();
    if (heads.isEmpty) return _empty('No messages yet.\nSMS and OTPs from the SIM appear here.');
    return ListView.builder(padding: const EdgeInsets.symmetric(vertical: 8),
        itemCount: heads.length, itemBuilder: (_, i) {
      final e = heads[i] as Map;
      return GlassCard(child: ListTile(
        leading: const CircleAvatar(backgroundColor: Color(0x14EDEDEA),
            child: Icon(Icons.person, color: platinum, size: 20)),
        title: Text('${e['address']}', style: const TextStyle(color: ink,
            fontWeight: FontWeight.w600)),
        subtitle: Text('${e['body']}', maxLines: 2, style: const TextStyle(color: dim)),
        onTap: () => openThread('${e['address']}'),
      ));
    });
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
                    Padding(padding: const EdgeInsets.all(16),
                        child: Text(address, style: const TextStyle(color: ink,
                            fontSize: 20, fontWeight: FontWeight.w700))),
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
                              child: Text('${e['body']}',
                                  style: const TextStyle(color: ink))));
                    })),
                    Padding(padding: const EdgeInsets.all(10), child: Row(children: [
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
      Expanded(child: list.isEmpty
          ? _empty('No contacts synced yet.')
          : ListView.builder(padding: const EdgeInsets.symmetric(vertical: 8),
              itemCount: list.length, itemBuilder: (_, i) {
              final e = list[i] as Map;
              return GlassCard(child: ListTile(
                leading: CircleAvatar(backgroundColor: const Color(0x14EDEDEA),
                    child: Text('${e['name']}'.isEmpty ? '?' : '${e['name']}'[0].toUpperCase(),
                        style: const TextStyle(color: platinum,
                            fontWeight: FontWeight.w700))),
                title: Text('${e['name']}', style: const TextStyle(color: ink,
                    fontWeight: FontWeight.w600)),
                subtitle: Text('${e['number']}', style: const TextStyle(color: dim)),
                trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                  IconButton(icon: const Icon(Icons.chat_bubble_outline, color: dim),
                      onPressed: () => openThread('${e['number']}')),
                  IconButton(icon: const Icon(Icons.call, color: green),
                      onPressed: () => relay.send({'type': 'dial', 'number': '${e['number']}'})),
                ]),
              ));
            })),
    ]);
  }

  Widget _section(String t) => Padding(padding: const EdgeInsets.only(top: 8, bottom: 10),
      child: Row(children: [
        Text(t.toUpperCase(), style: const TextStyle(color: dim, fontSize: 10,
            fontWeight: FontWeight.w700, letterSpacing: 2.8)),
        const SizedBox(width: 12),
        Expanded(child: Container(height: 1, color: platinum.withOpacity(0.1))),
      ]));

  Widget settings() => FutureBuilder<SharedPreferences>(
      future: SharedPreferences.getInstance(),
      builder: (ctx, snap) {
        if (!snap.hasData) return const Center(
            child: CircularProgressIndicator(color: platinum));
        final p = snap.data!;
        final code = TextEditingController(text: p.getString('code') ?? '');
        final host = TextEditingController(text: p.getString('host') ?? '');
        final relayUrl = TextEditingController(text: p.getString('relayUrl') ?? '');
        final devName = TextEditingController(text: p.getString('deviceName') ?? 'iPhone');
        var mode = p.getString('mode') ?? 'local';
        var keepalive = p.getBool('keepalive') ?? true;
        Widget field(TextEditingController c, String label) => Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: TextField(controller: c, style: const TextStyle(color: ink),
                decoration: InputDecoration(labelText: label)));
        return StatefulBuilder(builder: (ctx, setSheet) =>
            ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 24), children: [
              _section('Pairing'),
              GlassCard(margin: EdgeInsets.zero, child: Padding(
                padding: const EdgeInsets.all(16), child: Column(children: [
                  field(devName, 'This device name (e.g. iPhone XS)'),
                  field(code, 'Pairing code (from S8 gateway)'),
                  field(host, 'S8 local IP (same Wi-Fi mode)'),
                  field(relayUrl, 'Internet relay URL (wss://…)'),
                  SegmentedButton<String>(
                    style: SegmentedButton.styleFrom(
                        backgroundColor: graphiteCard.withOpacity(0.65),
                        foregroundColor: dim, selectedForegroundColor: bg,
                        selectedBackgroundColor: platinum,
                        side: const BorderSide(color: cardBorder)),
                    segments: const [
                      ButtonSegment(value: 'local', label: Text('Same Wi-Fi')),
                      ButtonSegment(value: 'internet', label: Text('Internet relay')),
                    ],
                    selected: {mode},
                    onSelectionChanged: (s) => setSheet(() => mode = s.first),
                  ),
                  const SizedBox(height: 16),
                  SizedBox(width: double.infinity, child: FilledButton(
                    style: FilledButton.styleFrom(backgroundColor: platinum,
                        foregroundColor: bg,
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14))),
                    onPressed: () async {
                      await p.setString('code', code.text.trim().toUpperCase());
                      await p.setString('host', host.text.trim());
                      await p.setString('relayUrl', relayUrl.text.trim());
                      await p.setString('mode', mode);
                      await p.setString('deviceName', devName.text.trim().isEmpty ? 'iPhone' : devName.text.trim());
                      await p.setBool('keepalive', keepalive);
                      if (keepalive) { relay.startKeepalive(); } else { relay.stopKeepalive(); }
                      relay.connect();
                    }, child: const Text('Save + connect',
                        style: TextStyle(fontWeight: FontWeight.w800)))),
                ]))),
              const SizedBox(height: 20),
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
                    subtitle: Text('${m['transport']} · ${m['online'] == true ? 'online' : 'offline'}',
                        style: const TextStyle(color: dim)),
                  );
                }),
              ])),
              const SizedBox(height: 20),
              _section('Audio mode (gateway)'),
              GlassCard(margin: EdgeInsets.zero, child: Padding(
                padding: const EdgeInsets.all(16), child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Row(children: [
                      OutlinedButton(
                          style: OutlinedButton.styleFrom(foregroundColor: platinum,
                              side: const BorderSide(color: cardBorderHi)),
                          onPressed: () => relay.send({'type': 'set_audio_mode', 'mode': 'voicecall'}),
                          child: const Text('Call audio')),
                      const SizedBox(width: 12),
                      OutlinedButton(
                          style: OutlinedButton.styleFrom(foregroundColor: platinum,
                              side: const BorderSide(color: cardBorderHi)),
                          onPressed: () => relay.send({'type': 'set_audio_mode', 'mode': 'acoustic'}),
                          child: const Text('Acoustic (speaker)')),
                    ]),
                    const Padding(padding: EdgeInsets.only(top: 14),
                        child: Text('If call audio is silent, switch to Acoustic and keep the S8 near you. '
                            'Incoming call alerts need the app recently opened — sideloaded apps cannot use VoIP push. '
                            'For answer/end to work, on the S8 open SIM Relay Gateway and tap "Set as default phone app".',
                            style: TextStyle(color: dim))),
                  ]))),
              const SizedBox(height: 20),
              _section('Diagnostics log'),
              GlassCard(margin: EdgeInsets.zero, child: Padding(
                padding: const EdgeInsets.all(16), child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start, children: [
                    if (relay.log.isEmpty)
                      const Text('No events yet.', style: TextStyle(color: dim)),
                    ...relay.log.map((e) => Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Text(e, style: const TextStyle(color: dim, fontSize: 12)))),
                  ]))),
            ]));
      });
}
