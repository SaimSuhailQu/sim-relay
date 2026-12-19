import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:pointycastle/export.dart';

/// SIM Relay protocol v2 end-to-end encryption (v1.4.0) — mirror of
/// the gateway's Crypto.kt. AES-256-GCM for control/SMS + audio,
/// HKDF-SHA256 session keys from pairing code + QR pairing secret,
/// per-session salts, per-direction keys, counter nonces, AAD binds
/// direction + device id, replayed counters rejected. The internet
/// relay only forwards ciphertext envelopes.
class SimKeys {
  final Uint8List c2g, g2c;
  const SimKeys(this.c2g, this.g2c);
}

Uint8List hkdfSha256(List<int> ikm, List<int> salt, String info,
    [int len = 32]) {
  final prk = Hmac(sha256, salt.isEmpty ? Uint8List(32) : salt)
      .convert(ikm)
      .bytes;
  final infoB = utf8.encode(info);
  var out = <int>[];
  var t = <int>[];
  var i = 1;
  while (out.length < len) {
    t = Hmac(sha256, prk).convert([...t, ...infoB, i]).bytes;
    out = [...out, ...t];
    i++;
  }
  return Uint8List.fromList(out.sublist(0, len));
}

SimKeys deriveKeys(String code, String secret, List<int> gwSalt,
    List<int> clientSalt) {
  final master = hkdfSha256(utf8.encode('$code:$secret'),
      [...gwSalt, ...clientSalt], 'simrelay-v2-master');
  return SimKeys(
    hkdfSha256(master, const [], 'simrelay-v2-c2g'),
    hkdfSha256(master, const [], 'simrelay-v2-g2c'),
  );
}

Uint8List _aad(String direction, String deviceId) =>
    Uint8List.fromList(utf8.encode('simrelay-v2|$direction|$deviceId'));

Uint8List aesGcmEncrypt(
    Uint8List key, Uint8List nonce, Uint8List aad, List<int> plaintext) {
  final cipher = GCMBlockCipher(AESEngine())
    ..init(true, AEADParameters(KeyParameter(key), 128, nonce, aad));
  return cipher.process(Uint8List.fromList(plaintext));
}

/// Throws on tamper / wrong key / wrong AAD.
Uint8List aesGcmDecrypt(
    Uint8List key, Uint8List nonce, Uint8List aad, List<int> ciphertext) {
  final cipher = GCMBlockCipher(AESEngine())
    ..init(false, AEADParameters(KeyParameter(key), 128, nonce, aad));
  return cipher.process(Uint8List.fromList(ciphertext));
}

Uint8List nonceFor(Uint8List prefix4, int counter) {
  final n = Uint8List(12);
  n.setRange(0, 4, prefix4);
  var v = counter;
  for (var i = 11; i >= 4; i--) {
    n[i] = v & 0xFF;
    v >>= 8;
  }
  return n;
}

int counterOf(List<int> nonce) {
  var v = 0;
  for (var i = 4; i < 12; i++) {
    v = (v << 8) | nonce[i];
  }
  return v;
}

/// One encrypted session with the gateway (client side).
class SimSession {
  final String deviceId;
  final SimKeys keys;
  final Uint8List _sendPrefix;
  int _sendCounter = 0;
  int _lastRecvCounter = -1;
  SimSession(this.deviceId, this.keys, [Uint8List? sendPrefix])
      : _sendPrefix = sendPrefix ?? randomBytes(4);

  static final _rng = math.Random.secure();
  static Uint8List randomBytes(int n) =>
      Uint8List.fromList(List.generate(n, (_) => _rng.nextInt(256)));

  /// Encrypt control/SMS JSON into an envelope JSON string.
  String encryptText(String plaintext) {
    final nonce = nonceFor(_sendPrefix, _sendCounter++);
    final ct = aesGcmEncrypt(
        keys.c2g, nonce, _aad('c2g', deviceId), utf8.encode(plaintext));
    return jsonEncode({
      'type': 'enc',
      'v': 2,
      'd': deviceId,
      'n': base64Encode(nonce),
      'c': base64Encode(ct),
    });
  }

  /// Decrypt an envelope; null on tamper/replay/wrong session.
  String? decryptText(String nonceB64, String ctB64) {
    try {
      final nonce = base64Decode(nonceB64);
      if (nonce.length != 12) return null;
      final ctr = counterOf(nonce);
      if (ctr <= _lastRecvCounter) return null; // replay / stale
      final pt = aesGcmDecrypt(
          keys.g2c, nonce, _aad('g2c', deviceId), base64Decode(ctB64));
      _lastRecvCounter = ctr;
      return utf8.decode(pt);
    } catch (_) {
      return null;
    }
  }

  /// Binary audio frame: "SR2A" + idLen + deviceId + nonce + ct.
  Uint8List encryptAudio(List<int> frame) {
    final nonce = nonceFor(_sendPrefix, _sendCounter++);
    final ct =
        aesGcmEncrypt(keys.c2g, nonce, _aad('c2g', deviceId), frame);
    final id = utf8.encode(deviceId);
    return Uint8List.fromList(
        [...utf8.encode('SR2A'), id.length, ...id, ...nonce, ...ct]);
  }

  /// Decrypt an SR2A frame addressed to us; null otherwise.
  Uint8List? decryptAudio(List<int> frame) {
    try {
      if (frame.length < 5 + 12 + 16) return null;
      if (utf8.decode(frame.sublist(0, 4)) != 'SR2A') return null;
      final idLen = frame[4];
      if (frame.length < 5 + idLen + 12 + 16) return null;
      final id = utf8.decode(frame.sublist(5, 5 + idLen));
      if (id != deviceId) return null; // another device's copy
      final nonce = Uint8List.fromList(frame.sublist(5 + idLen, 5 + idLen + 12));
      final ctr = counterOf(nonce);
      if (ctr <= _lastRecvCounter) return null;
      final pt = aesGcmDecrypt(keys.g2c, nonce, _aad('g2c', deviceId),
          frame.sublist(5 + idLen + 12));
      _lastRecvCounter = ctr;
      return pt;
    } catch (_) {
      return null;
    }
  }
}

/// Exponential backoff with full jitter — same formula as gateway.
class Backoff {
  static const baseMs = 1000;
  static const capMs = 30000;
  static int ceilingMs(int attempt) {
    var d = baseMs;
    for (var i = 0; i < attempt.clamp(0, 10); i++) {
      d = math.min(capMs, d * 2);
    }
    return math.min(capMs, d);
  }

  /// Full jitter: uniform in [ceiling/2, ceiling]. rand in [0,1).
  static int delayMs(int attempt, double rand) {
    final c = ceilingMs(attempt);
    return c ~/ 2 + (rand.clamp(0.0, 0.999999) * (c ~/ 2)).floor();
  }
}
