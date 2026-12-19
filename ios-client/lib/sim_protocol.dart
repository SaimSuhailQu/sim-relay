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

/// ---- v1.5.0 pure helpers (mirror of gateway Rules.kt) ----
String digitsOnly(String n) => n.replaceAll(RegExp(r'[^0-9]'), '');

bool sameNumber(String a, String b) {
  final da = digitsOnly(a), db = digitsOnly(b);
  return da.length >= 10 &&
      db.length >= 10 &&
      da.substring(da.length - 10) == db.substring(db.length - 10);
}

bool inSilentHours(int nowMin, int startMin, int endMin, bool enabled) {
  if (!enabled || startMin == endMin) return false;
  final now = ((nowMin % 1440) + 1440) % 1440;
  return startMin < endMin
      ? (now >= startMin && now < endMin)
      : (now >= startMin || now < endMin);
}

String? spamMatch(String body, List<dynamic> keywords) {
  final b = body.toLowerCase();
  for (final k in keywords) {
    final kw = '$k'.trim().toLowerCase();
    if (kw.isNotEmpty && b.contains(kw)) return kw;
  }
  return null;
}

const _t9 = {
  'a': '2', 'b': '2', 'c': '2', 'd': '3', 'e': '3', 'f': '3',
  'g': '4', 'h': '4', 'i': '4', 'j': '5', 'k': '5', 'l': '5',
  'm': '6', 'n': '6', 'o': '6', 'p': '7', 'q': '7', 'r': '7',
  's': '7', 't': '8', 'u': '8', 'v': '8', 'w': '9', 'x': '9',
  'y': '9', 'z': '9',
};
String t9Digits(String name) => name
    .toLowerCase()
    .split('')
    .map((c) => _t9[c] ?? '')
    .join();

bool t9Match(String name, String number, String typed) {
  final q = digitsOnly(typed);
  if (q.length < 2) return false;
  if (digitsOnly(number).contains(q)) return true;
  return name
      .toLowerCase()
      .split(RegExp(r'[^a-z]+'))
      .any((w) => w.isNotEmpty && t9Digits(w).startsWith(q));
}

String initialsOf(String name, [String number = '']) {
  final words =
      name.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
  if (words.isEmpty) return digitsOnly(number).isNotEmpty ? '#' : '?';
  if (words.length == 1) return words.first[0].toUpperCase();
  return (words.first[0] + words.last[0]).toUpperCase();
}

/// OTP/code extraction: prefer a 4-8 digit code near otp/code/pin words.
String? extractOtpCode(String body) {
  final near = RegExp(r'(?:otp|code|pin|verification|verify)[^0-9]{0,24}(\d{4,8})',
          caseSensitive: false)
      .firstMatch(body);
  if (near != null) return near.group(1);
  return RegExp(r'\b\d{4,8}\b').firstMatch(body)?.group(0);
}

/// Conversation export text (share sheet / clipboard).
String exportConversation(String address, List<dynamic> items) {
  final buf = StringBuffer('SIM Relay conversation with $address\n');
  final sorted = [...items]
    ..sort((a, b) => ((a as Map)['date'] as num? ?? 0)
        .compareTo((b as Map)['date'] as num? ?? 0));
  for (final e in sorted) {
    final m = e as Map;
    final dt = DateTime.fromMillisecondsSinceEpoch((m['date'] as num?)?.toInt() ?? 0);
    final who = m['kind'] == 2 ? 'Me' : address;
    buf.writeln(
        '[${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')} '
        '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}] $who: ${m['body'] ?? ''}');
  }
  return buf.toString();
}
