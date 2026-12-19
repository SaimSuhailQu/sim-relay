import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

const bg = Color(0xFF070708), card = Color(0xFF16161A), ink = Color(0xFFF2F2F5),
    dim = Color(0xFF9A9AA5), green = Color(0xFF3CDC78), red = Color(0xFFFF5A5A), teal = Color(0xFF2DD4BF);

void main() => runApp(const App());

class App extends StatelessWidget {
  const App({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData.dark().copyWith(scaffoldBackgroundColor: bg,
            colorScheme: const ColorScheme.dark(primary: teal, surface: card)),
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
      case 'error':
        status = '${o['message']}'; break;
    }
    onChange();
  }

  void send(Map<String, dynamic> o) {
    o['deviceId'] = deviceId; o['deviceName'] = deviceName;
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
  int tab = 0;
  String dial = '', search = '';
  @override
  void initState() {
    super.initState();
    relay.onChange = () { if (mounted) setState(() {}); };
    relay.diag('App started');
    WidgetsBinding.instance.addObserver(this);
    // First frame renders before ANY optional startup. Notification
    // permission and connection run independently, neither chained off
    // the other, so a failure in one cannot take down launch.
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
      appBar: AppBar(backgroundColor: bg, title: const Text('SIM Relay'),
          actions: [IconButton(icon: const Icon(Icons.refresh), onPressed: () { relay.connect(); })]),
      body: Stack(children: [
        Column(children: [
          Container(width: double.infinity, color: card, padding: const EdgeInsets.all(12),
              child: Text('${relay.status}${relay.sim.isNotEmpty ? ' · ${relay.sim}' : ''}',
                  style: TextStyle(color: relay.authed ? green : dim))),
          if (relay.callState == 'answered_elsewhere')
            Container(width: double.infinity, color: card, padding: const EdgeInsets.all(12),
                child: Text('Call answered on ${relay.callOwnerName.isEmpty ? 'another device' : relay.callOwnerName}',
                    style: const TextStyle(color: teal))),
          Expanded(child: [dialer(), recents(), messages(), contactsTab(), settings()][tab]),
        ]),
        if (inCall) callOverlay(),
      ]),
      bottomNavigationBar: NavigationBar(backgroundColor: card, selectedIndex: tab,
          onDestinationSelected: (i) => setState(() => tab = i),
          destinations: const [
            NavigationDestination(icon: Icon(Icons.dialpad), label: 'Dialer'),
            NavigationDestination(icon: Icon(Icons.history), label: 'Recents'),
            NavigationDestination(icon: Icon(Icons.message), label: 'Messages'),
            NavigationDestination(icon: Icon(Icons.contacts), label: 'Contacts'),
            NavigationDestination(icon: Icon(Icons.settings), label: 'Settings'),
          ]),
    );
  }

  Widget callOverlay() => Positioned.fill(child: Container(color: bg.withOpacity(0.97),
      child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
        Text(relay.callState == 'ringing' ? 'Incoming call' : relay.callState,
            style: const TextStyle(color: dim, fontSize: 16)),
        const SizedBox(height: 12),
        Text(relay.callName.isNotEmpty ? relay.callName : relay.callNumber,
            style: const TextStyle(color: ink, fontSize: 34, fontWeight: FontWeight.bold)),
        Text(relay.callNumber, style: const TextStyle(color: dim, fontSize: 18)),
        const SizedBox(height: 32),
        if (relay.callState == 'active') dtmfPad(),
        const SizedBox(height: 24),
        Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          if (relay.callState == 'ringing')
            FloatingActionButton(backgroundColor: green, onPressed: () => relay.send({'type': 'answer'}),
                child: const Icon(Icons.call, color: Colors.black)),
          const SizedBox(width: 32),
          FloatingActionButton(backgroundColor: red,
              onPressed: () => relay.send({'type': relay.callState == 'ringing' ? 'reject' : 'hangup'}),
              child: const Icon(Icons.call_end, color: Colors.white)),
        ]),
      ])));

  Widget dtmfPad() => Wrap(spacing: 12, runSpacing: 8, alignment: WrapAlignment.center,
      children: '123456789*0#'.split('').map((d) => OutlinedButton(
          onPressed: () => relay.send({'type': 'dtmf', 'digit': d}), child: Text(d))).toList());

  Widget dialer() => Column(children: [
        const Spacer(),
        Text(dial.isEmpty ? 'Enter number' : dial,
            style: TextStyle(color: dial.isEmpty ? dim : ink, fontSize: 36)),
        const SizedBox(height: 16),
        Wrap(spacing: 18, runSpacing: 10, alignment: WrapAlignment.center,
            children: '123456789*0#'.split('').map((d) => SizedBox(width: 76, height: 64,
                child: OutlinedButton(onPressed: () => setState(() => dial += d),
                    child: Text(d, style: const TextStyle(fontSize: 26))))).toList()),
        const SizedBox(height: 16),
        Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          FloatingActionButton(backgroundColor: green,
              onPressed: dial.isEmpty ? null : () => relay.send({'type': 'dial', 'number': dial}),
              child: const Icon(Icons.call, color: Colors.black)),
          const SizedBox(width: 24),
          IconButton(icon: const Icon(Icons.backspace),
              onPressed: () => setState(() => dial = dial.isEmpty ? '' : dial.substring(0, dial.length - 1))),
        ]),
        const Spacer(),
      ]);

  Widget recents() => ListView.builder(itemCount: relay.callLog.length, itemBuilder: (_, i) {
        final e = relay.callLog[i] as Map;
        final kind = e['kind'] == 3 ? 'Missed' : e['kind'] == 2 ? 'Outgoing' : 'Incoming';
        return ListTile(
          leading: Icon(Icons.call, color: e['kind'] == 3 ? red : teal),
          title: Text('${(e['name'] as String?)?.isNotEmpty == true ? e['name'] : e['number']}',
              style: const TextStyle(color: ink)),
          subtitle: Text('$kind · ${DateTime.fromMillisecondsSinceEpoch(e['date'] as int)}',
              style: const TextStyle(color: dim)),
          trailing: IconButton(icon: const Icon(Icons.call, color: green),
              onPressed: () => relay.send({'type': 'dial', 'number': '${e['number']}'})),
        );
      });

  Widget messages() {
    final heads = relay.sms.where((e) => (e as Map)['threadHead'] == true).toList();
    return ListView.builder(itemCount: heads.length, itemBuilder: (_, i) {
      final e = heads[i] as Map;
      return ListTile(
        title: Text('${e['address']}', style: const TextStyle(color: ink)),
        subtitle: Text('${e['body']}', maxLines: 2, style: const TextStyle(color: dim)),
        onTap: () => openThread('${e['address']}'),
      );
    });
  }

  void openThread(String address) {
    final ctrl = TextEditingController();
    showModalBottomSheet(context: context, isScrollControlled: true, backgroundColor: card,
        builder: (ctx) => StatefulBuilder(builder: (ctx, setSheet) {
              final thread = relay.sms.where((e) => (e as Map)['address'] == address).toList().reversed.toList();
              return Padding(padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
                  child: SizedBox(height: 560, child: Column(children: [
                    Padding(padding: const EdgeInsets.all(16),
                        child: Text(address, style: const TextStyle(color: ink, fontSize: 20))),
                    Expanded(child: ListView.builder(itemCount: thread.length, itemBuilder: (_, i) {
                      final e = thread[i] as Map; final mine = e['kind'] == 2;
                      return Align(alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
                          child: Container(margin: const EdgeInsets.all(6), padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(color: mine ? teal.withOpacity(0.25) : bg,
                                  borderRadius: BorderRadius.circular(12)),
                              child: Text('${e['body']}', style: const TextStyle(color: ink))));
                    })),
                    Row(children: [
                      Expanded(child: TextField(controller: ctrl,
                          style: const TextStyle(color: ink),
                          decoration: const InputDecoration(hintText: 'Message'))),
                      IconButton(icon: const Icon(Icons.send, color: teal), onPressed: () {
                        if (ctrl.text.trim().isEmpty) return;
                        final id = DateTime.now().millisecondsSinceEpoch.toString();
                        relay.send({'type': 'send_sms', 'to': address, 'body': ctrl.text.trim(), 'id': id});
                        relay.sms.insert(0, {'address': address, 'body': ctrl.text.trim(),
                            'date': DateTime.now().millisecondsSinceEpoch, 'kind': 2, 'threadHead': false});
                        ctrl.clear(); setSheet(() {}); setState(() {});
                      }),
                    ]),
                  ])));
            }));
  }

  Widget contactsTab() {
    final list = relay.contacts.where((e) {
      final m = e as Map;
      return '${m['name']} ${m['number']}'.toLowerCase().contains(search.toLowerCase());
    }).toList();
    return Column(children: [
      Padding(padding: const EdgeInsets.all(12), child: TextField(
          style: const TextStyle(color: ink),
          decoration: const InputDecoration(hintText: 'Search contacts', prefixIcon: Icon(Icons.search)),
          onChanged: (v) => setState(() => search = v))),
      Expanded(child: ListView.builder(itemCount: list.length, itemBuilder: (_, i) {
        final e = list[i] as Map;
        return ListTile(
          title: Text('${e['name']}', style: const TextStyle(color: ink)),
          subtitle: Text('${e['number']}', style: const TextStyle(color: dim)),
          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
            IconButton(icon: const Icon(Icons.message, color: teal),
                onPressed: () => openThread('${e['number']}')),
            IconButton(icon: const Icon(Icons.call, color: green),
                onPressed: () => relay.send({'type': 'dial', 'number': '${e['number']}'})),
          ]),
        );
      })),
    ]);
  }

  Widget settings() => FutureBuilder<SharedPreferences>(
      future: SharedPreferences.getInstance(),
      builder: (ctx, snap) {
        if (!snap.hasData) return const Center(child: CircularProgressIndicator());
        final p = snap.data!;
        final code = TextEditingController(text: p.getString('code') ?? '');
        final host = TextEditingController(text: p.getString('host') ?? '');
        final relayUrl = TextEditingController(text: p.getString('relayUrl') ?? '');
        final devName = TextEditingController(text: p.getString('deviceName') ?? 'iPhone');
        var mode = p.getString('mode') ?? 'local';
        var keepalive = p.getBool('keepalive') ?? true;
        return StatefulBuilder(builder: (ctx, setSheet) => ListView(padding: const EdgeInsets.all(16), children: [
              const Text('Pairing', style: TextStyle(color: ink, fontSize: 20)),
              TextField(controller: devName, style: const TextStyle(color: ink),
                  decoration: const InputDecoration(labelText: 'This device name (e.g. iPhone XS)')),
              TextField(controller: code, style: const TextStyle(color: ink),
                  decoration: const InputDecoration(labelText: 'Pairing code (from S8 gateway)')),
              TextField(controller: host, style: const TextStyle(color: ink),
                  decoration: const InputDecoration(labelText: 'S8 local IP (same Wi-Fi mode)')),
              TextField(controller: relayUrl, style: const TextStyle(color: ink),
                  decoration: const InputDecoration(labelText: 'Internet relay URL (wss://…)')),
              const SizedBox(height: 12),
              SegmentedButton<String>(
                segments: const [
                  ButtonSegment(value: 'local', label: Text('Same Wi-Fi')),
                  ButtonSegment(value: 'internet', label: Text('Internet relay')),
                ],
                selected: {mode},
                onSelectionChanged: (s) => setSheet(() => mode = s.first),
              ),
              const SizedBox(height: 16),
              FilledButton(onPressed: () async {
                await p.setString('code', code.text.trim().toUpperCase());
                await p.setString('host', host.text.trim());
                await p.setString('relayUrl', relayUrl.text.trim());
                await p.setString('mode', mode);
                await p.setString('deviceName', devName.text.trim().isEmpty ? 'iPhone' : devName.text.trim());
                await p.setBool('keepalive', keepalive);
                if (keepalive) { relay.startKeepalive(); } else { relay.stopKeepalive(); }
                relay.connect();
              }, child: const Text('Save + connect')),
              const SizedBox(height: 24),
              SwitchListTile(
                title: const Text('Background keepalive', style: TextStyle(color: ink)),
                subtitle: const Text('Stay connected for incoming calls/SMS while backgrounded. '
                    'Uses some battery. Do not force-quit the app — if iOS kills it, alerts resume on reopen.',
                    style: TextStyle(color: dim)),
                value: keepalive,
                onChanged: (v) => setSheet(() => keepalive = v),
              ),
              const SizedBox(height: 16),
              const Text('Connected devices', style: TextStyle(color: ink, fontSize: 20)),
              const SizedBox(height: 8),
              if (relay.devices.isEmpty)
                const Text('No devices reported yet — connect first.', style: TextStyle(color: dim)),
              ...relay.devices.map((d) {
                final m = d as Map;
                final mine = '${m['id']}' == relay.deviceId;
                return ListTile(
                  dense: true,
                  leading: Icon(Icons.circle, size: 12,
                      color: m['online'] == true ? green : dim),
                  title: Text('${m['name']}${mine ? ' (this device)' : ''}',
                      style: const TextStyle(color: ink)),
                  subtitle: Text('${m['transport']} · ${m['online'] == true ? 'online' : 'offline'}',
                      style: const TextStyle(color: dim)),
                );
              }),
              const SizedBox(height: 24),
              const Text('Audio mode (gateway)', style: TextStyle(color: ink, fontSize: 20)),
              Row(children: [
                OutlinedButton(onPressed: () => relay.send({'type': 'set_audio_mode', 'mode': 'voicecall'}),
                    child: const Text('Call audio')),
                const SizedBox(width: 12),
                OutlinedButton(onPressed: () => relay.send({'type': 'set_audio_mode', 'mode': 'acoustic'}),
                    child: const Text('Acoustic (speaker)')),
              ]),
              const Padding(padding: EdgeInsets.only(top: 16),
                  child: Text('If call audio is silent, switch to Acoustic and keep the S8 near you. '
                      'Incoming call alerts need the app recently opened — sideloaded apps cannot use VoIP push.',
                      style: TextStyle(color: dim))),
              const SizedBox(height: 24),
              const Text('Diagnostics log', style: TextStyle(color: ink, fontSize: 20)),
              const SizedBox(height: 8),
              if (relay.log.isEmpty)
                const Text('No events yet.', style: TextStyle(color: dim)),
              ...relay.log.map((e) => Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(e, style: const TextStyle(color: dim, fontSize: 12)))),
            ]));
      });
}
