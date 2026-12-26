import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:sim_relay_client/sim_protocol.dart';

List<int> unhex(String s) => List.generate(
    s.length ~/ 2, (i) => int.parse(s.substring(i * 2, i * 2 + 2), radix: 16));
String hex(List<int> b) =>
    b.map((e) => e.toRadixString(16).padLeft(2, '0')).join();

void main() {
  final keys = deriveKeys('ABCD2345', '0123456789abcdef0123456789abcdef',
      unhex('000102030405060708090a0b0c0d0e0f'),
      unhex('101112131415161718191a1b1c1d1e1f'));

  test('HKDF session keys match cross-language vector', () {
    expect(hex(keys.c2g),
        'ab4fc04c5ed3e3e4d1d1b7b766e550316dc424aaf3e6d05d694763be1ae8b6f6');
    expect(hex(keys.g2c),
        '28305d9705726e991f79a9d1c51cf01317fbab373442a9ce55a18710c7478e35');
  });

  test('AES-GCM matches cross-language vector', () {
    final nonce = unhex('aabbccdd0000000000000001');
    final ct = aesGcmEncrypt(
        keys.c2g,
        Uint8List.fromList(nonce),
        Uint8List.fromList(utf8.encode('simrelay-v2|c2g|dev-test')),
        utf8.encode('{"type":"ping","deviceId":"dev-test"}'));
    expect(base64Encode(ct),
        '0Rpo33p9x48F5prM4q3moXndAQfEGcnFWpWjZGCUyg6Pnbwx3YLTDACBuXD+arMd7dvZuv8=');
  });

  // Gateway-style envelope builders: the real gateway encrypts g2c
  // with AAD 'g2c' and decrypts c2g with AAD 'c2g' (Crypto.kt).
  Map<String, dynamic> gwEnvelope(String pt, int ctr) {
    final nonce = nonceFor(Uint8List.fromList([1, 2, 3, 4]), ctr);
    final ct = aesGcmEncrypt(keys.g2c, nonce,
        Uint8List.fromList(utf8.encode('simrelay-v2|g2c|dev-1')),
        utf8.encode(pt));
    return {'n': base64Encode(nonce), 'c': base64Encode(ct)};
  }

  test('session text round-trip, tamper and replay rejected', () {
    final client = SimSession('dev-1', keys);
    // Client -> gateway: manual decrypt with c2g key/AAD.
    final env = jsonDecode(client.encryptText('{"type":"ping"}'))
        as Map<String, dynamic>;
    final pt = aesGcmDecrypt(
        keys.c2g,
        base64Decode(env['n'] as String),
        Uint8List.fromList(utf8.encode('simrelay-v2|c2g|dev-1')),
        base64Decode(env['c'] as String));
    expect(utf8.decode(pt), '{"type":"ping"}');
    // Gateway -> client via session decrypt.
    final g1 = gwEnvelope('{"type":"pong"}', 5);
    expect(client.decryptText(g1['n'] as String, g1['c'] as String),
        '{"type":"pong"}');
    // Replay and stale counter rejected.
    expect(client.decryptText(g1['n'] as String, g1['c'] as String), isNull);
    final g0 = gwEnvelope('{"type":"pong"}', 4);
    expect(client.decryptText(g0['n'] as String, g0['c'] as String), isNull);
    // Tampered ciphertext rejected.
    final g2 = gwEnvelope('{"type":"pong"}', 6);
    final raw = base64Decode(g2['c'] as String);
    raw[0] ^= 1;
    expect(client.decryptText(g2['n'] as String, base64Encode(raw)), isNull);
  });

  test('audio frame round-trip; plaintext frame rejected', () {
    final client = SimSession('dev-1', keys);
    final frame = List<int>.filled(640, 0x2a);
    // Gateway-style SR2A frame (g2c).
    Uint8List gwAudio(int ctr, String id) {
      final nonce = nonceFor(Uint8List.fromList([5, 6, 7, 8]), ctr);
      final ct = aesGcmEncrypt(keys.g2c, nonce,
          Uint8List.fromList(utf8.encode('simrelay-v2|g2c|$id')), frame);
      final idB = utf8.encode(id);
      return Uint8List.fromList(
          [...utf8.encode('SR2A'), idB.length, ...idB, ...nonce, ...ct]);
    }

    final env = gwAudio(1, 'dev-1');
    expect(client.decryptAudio(env), frame);
    expect(client.decryptAudio(env), isNull); // replay
    expect(client.decryptAudio(frame), isNull); // plaintext rejected
    expect(client.decryptAudio(gwAudio(2, 'dev-2')), isNull); // not ours
    // Client uplink frame decrypts with c2g key/AAD.
    final up = client.encryptAudio(frame);
    final idLen = up[4];
    final upPt = aesGcmDecrypt(
        keys.c2g,
        Uint8List.fromList(up.sublist(5 + idLen, 5 + idLen + 12)),
        Uint8List.fromList(utf8.encode('simrelay-v2|c2g|dev-1')),
        up.sublist(5 + idLen + 12));
    expect(upPt, frame);
  });

  test('backoff ceilings and jitter bounds', () {
    expect(Backoff.ceilingMs(0), 1000);
    expect(Backoff.ceilingMs(1), 2000);
    expect(Backoff.ceilingMs(2), 4000);
    expect(Backoff.ceilingMs(4), 16000);
    expect(Backoff.ceilingMs(5), 30000);
    expect(Backoff.ceilingMs(20), 30000);
    for (var a = 0; a <= 8; a++) {
      final c = Backoff.ceilingMs(a);
      expect(Backoff.delayMs(a, 0.0), greaterThanOrEqualTo(c ~/ 2));
      expect(Backoff.delayMs(a, 0.999), lessThanOrEqualTo(c));
    }
  });

  test('v1.5.0 T9 / initials / OTP / spam / silent hours', () {
    expect(t9Digits('Mamu'), '6268');
    expect(t9Match('Jamshad Mamu', '03001234567', '526'), isTrue);
    expect(t9Match('Jamshad Mamu', '03001234567', '626'), isTrue);
    expect(t9Match('Jamshad Mamu', '03001234567', '999'), isFalse);
    expect(initialsOf('Jamshad Mamu'), 'JM');
    expect(initialsOf('', '03001234567'), '#');
    expect(extractOtpCode('Your OTP is 482913. Do not share.'), '482913');
    expect(extractOtpCode('no code here'), isNull);
    expect(spamMatch('You won the LOTTERY', ['lottery']), 'lottery');
    expect(spamMatch('Your OTP is 123456', ['lottery']), isNull);
    expect(inSilentHours(23 * 60, 22 * 60, 7 * 60, true), isTrue);
    expect(inSilentHours(12 * 60, 22 * 60, 7 * 60, true), isFalse);
    expect(sameNumber('03001234567', '+92 300 1234567'), isTrue);
    final exp = exportConversation('03001234567', [
      {'date': 2000, 'kind': 2, 'body': 'reply'},
      {'date': 1000, 'kind': 1, 'body': 'hello'},
    ]);
    expect(exp.indexOf('hello') < exp.indexOf('reply'), isTrue);
  });

  test('v1.6.0 gateways: encode/decode/migrate/switch', () {
    final list = [
      GatewayProfile(id: 'a', name: 'S8 SIM', code: 'ABCD2345',
          host: '192.168.1.5', relayUrl: 'wss://r', mode: 'auto', secret: 's1'),
      GatewayProfile(id: 'b', name: 'Shop SIM', code: 'WXYZ6789', secret: 's2'),
    ];
    final back = decodeGateways(encodeGateways(list));
    expect(back.length, 2);
    expect(back[0].name, 'S8 SIM');
    expect(back[0].secret, 's1');
    expect(back[1].code, 'WXYZ6789');
    expect(decodeGateways(null), isEmpty);
    expect(decodeGateways('not json'), isEmpty);
    expect(decodeGateways('[{"name":"no id"}]'), isEmpty);
    // Legacy migration keeps existing pairing; empty code = nothing.
    final mig = migrateLegacyGateway(code: 'abcd2345', host: ' 10.0.0.2 ',
        relayUrl: 'wss://r', mode: '', secret: 'sec');
    expect(mig, isNotNull);
    expect(mig!.code, 'ABCD2345');
    expect(mig.host, '10.0.0.2');
    expect(mig.mode, 'auto');
    expect(mig.secret, 'sec');
    expect(migrateLegacyGateway(code: ' ', host: '', relayUrl: '',
        mode: 'auto', secret: ''), isNull);
    // Switching wraps; single/none never switches.
    expect(nextGatewayId(list, 'a'), 'b');
    expect(nextGatewayId(list, 'b'), 'a');
    expect(nextGatewayId(list, 'missing'), 'a');
    expect(nextGatewayId([list.first], 'a'), 'a');
    expect(activeGateway(list, 'b')!.name, 'Shop SIM');
    expect(activeGateway(list, 'missing')!.id, 'a');
    expect(activeGateway([], 'a'), isNull);
  });

  test('v1.6.0 version compare + pairing QR parse', () {
    expect(compareVersions('1.6.0', '1.5.0') > 0, isTrue);
    expect(compareVersions('1.5.0', '1.6.0') < 0, isTrue);
    expect(compareVersions('1.6.0', '1.6.0'), 0);
    expect(compareVersions('1.6', '1.6.0'), 0);
    expect(compareVersions('1.10.0', '1.9.9') > 0, isTrue);
    expect(compareVersions('2.0.0', '1.99.99') > 0, isTrue);
    final q = parsePairingQr(
        'simrelay://pair?code=abcd2345&host=192.168.1.5'
        '&relay=wss%3A%2F%2Fsim-relay.saimsuhailqu.workers.dev&s=0123abcd');
    expect(q, isNotNull);
    expect(q!['code'], 'ABCD2345');
    expect(q['host'], '192.168.1.5');
    expect(q['relay'], 'wss://sim-relay.saimsuhailqu.workers.dev');
    expect(q['secret'], '0123abcd');
    expect(parsePairingQr('https://example.com'), isNull);
    expect(parsePairingQr('simrelay://pair?host=1.2.3.4'), isNull);
    expect(parsePairingQr(''), isNull);
  });

  test('normalizeRelayUrl internet relay URL cleanup', () {
    expect(normalizeRelayUrl('https://sim-relay.saimsuhailqu.workers.dev/'),
        'wss://sim-relay.saimsuhailqu.workers.dev');
    expect(normalizeRelayUrl('sim-relay.saimsuhailqu.workers.dev'),
        'wss://sim-relay.saimsuhailqu.workers.dev');
    expect(normalizeRelayUrl('wss://example.com/?room=ABCD2345&role=client'),
        'wss://example.com');
    expect(normalizeRelayUrl(''), '');
  });
}
