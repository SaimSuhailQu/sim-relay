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

  test('session text round-trip, tamper and replay rejected', () {
    // Gateway side simulated by swapping direction keys.
    final gw = SimSession('dev-1', SimKeys(keys.g2c, keys.c2g));
    final client = SimSession('dev-1', keys);
    final env = jsonDecode(client.encryptText('{"type":"ping"}'))
        as Map<String, dynamic>;
    expect(gw.decryptText(env['n'] as String, env['c'] as String),
        '{"type":"ping"}');
    // Replay of the same envelope is rejected.
    expect(gw.decryptText(env['n'] as String, env['c'] as String), isNull);
    // Tampered ciphertext is rejected.
    final env2 = jsonDecode(client.encryptText('{"type":"ping"}'))
        as Map<String, dynamic>;
    final raw = base64Decode(env2['c'] as String);
    raw[0] ^= 1;
    expect(gw.decryptText(env2['n'] as String, base64Encode(raw)), isNull);
    // Envelope for another device does not decrypt here.
    final other = SimSession('dev-2', keys);
    final env3 = jsonDecode(other.encryptText('{"type":"ping"}'))
        as Map<String, dynamic>;
    expect(gw.decryptText(env3['n'] as String, env3['c'] as String), isNull);
  });

  test('audio frame round-trip; plaintext frame rejected', () {
    final gw = SimSession('dev-1', SimKeys(keys.g2c, keys.c2g));
    final client = SimSession('dev-1', keys);
    final frame = List<int>.filled(640, 0x2a);
    final env = gw.encryptAudio(frame);
    expect(client.decryptAudio(env), frame);
    expect(client.decryptAudio(env), isNull); // replay
    expect(client.decryptAudio(frame), isNull); // plaintext rejected
    final other = SimSession('dev-2', keys);
    expect(other.decryptAudio(gw.encryptAudio(frame)), isNull);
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
}
