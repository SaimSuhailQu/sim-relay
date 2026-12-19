// SIM Relay protocol v2 — web client crypto (WebCrypto).
// Byte-for-byte mirror of ios-client/lib/sim_protocol.dart and
// android-gateway Crypto.kt: HKDF-SHA256 session keys from pairing
// code + QR pairing secret, per-session salts, per-direction keys
// (c2g/g2c), AES-256-GCM, counter nonces (4-byte random prefix +
// 8-byte big-endian counter), AAD "simrelay-v2|<dir>|<deviceId>",
// replayed counters rejected. Verified against the shared vectors in
// tests/web_protocol.test.mjs (same vectors as Kotlin/Dart/Node).
// Requires a secure context (https or localhost) for crypto.subtle.

const enc = new TextEncoder();
const dec = new TextDecoder();
const subtle = () => {
  if (!globalThis.crypto || !globalThis.crypto.subtle) {
    throw new Error('WebCrypto unavailable — open this page over https:// (or localhost).');
  }
  return globalThis.crypto.subtle;
};

export const randomBytes = (n) => globalThis.crypto.getRandomValues(new Uint8Array(n));
export const b64encode = (bytes) => {
  let s = '';
  const b = new Uint8Array(bytes);
  for (let i = 0; i < b.length; i += 0x8000) {
    s += String.fromCharCode.apply(null, b.subarray(i, i + 0x8000));
  }
  return btoa(s);
};
export const b64decode = (str) => {
  const s = atob(str);
  const b = new Uint8Array(s.length);
  for (let i = 0; i < s.length; i++) b[i] = s.charCodeAt(i);
  return b;
};
export const hex = (bytes) =>
  Array.from(new Uint8Array(bytes), (x) => x.toString(16).padStart(2, '0')).join('');

export async function sha256Hex(text) {
  const digest = await subtle().digest('SHA-256', enc.encode(text));
  return hex(digest);
}

/// RFC 5869 HKDF-SHA256 via WebCrypto. Empty salt = 32 zero bytes,
/// exactly like the Dart/Kotlin mirrors.
export async function hkdfSha256(ikm, salt, info, len = 32) {
  const key = await subtle().importKey('raw', ikm, 'HKDF', false, ['deriveBits']);
  const bits = await subtle().deriveBits(
    { name: 'HKDF', hash: 'SHA-256',
      salt: salt && salt.length ? salt : new Uint8Array(32),
      info: enc.encode(info) },
    key, len * 8);
  return new Uint8Array(bits);
}

/// Raw per-direction key bytes (exported for vector tests).
export async function deriveKeyBytes(code, secret, gwSalt, clientSalt) {
  const salt = new Uint8Array(gwSalt.length + clientSalt.length);
  salt.set(gwSalt, 0); salt.set(clientSalt, gwSalt.length);
  const master = await hkdfSha256(enc.encode(code + ':' + secret), salt, 'simrelay-v2-master');
  return {
    c2g: await hkdfSha256(master, new Uint8Array(0), 'simrelay-v2-c2g'),
    g2c: await hkdfSha256(master, new Uint8Array(0), 'simrelay-v2-g2c'),
  };
}

const importAes = (bytes) =>
  subtle().importKey('raw', bytes, { name: 'AES-GCM' }, false, ['encrypt', 'decrypt']);

export async function deriveKeys(code, secret, gwSalt, clientSalt) {
  const raw = await deriveKeyBytes(code, secret, gwSalt, clientSalt);
  return { c2g: await importAes(raw.c2g), g2c: await importAes(raw.g2c) };
}

export function nonceFor(prefix4, counter) {
  const n = new Uint8Array(12);
  n.set(prefix4.subarray(0, 4), 0);
  let v = BigInt(counter);
  for (let i = 11; i >= 4; i--) { n[i] = Number(v & 0xffn); v >>= 8n; }
  return n;
}
export function counterOf(nonce) {
  let v = 0n;
  for (let i = 4; i < 12; i++) v = (v << 8n) | BigInt(nonce[i]);
  return Number(v);
}
const aad = (direction, deviceId) => enc.encode('simrelay-v2|' + direction + '|' + deviceId);

/// One encrypted session with the gateway (client side).
/// WebCrypto is async, so encrypt/decrypt run through promise queues:
/// counter order must equal wire order or the peer's replay check
/// drops overtaken messages (same rule as the gateway sendLock).
export class SimSession {
  constructor(deviceId, keys, opts = {}) {
    this.deviceId = deviceId;
    this.keys = keys;
    this.sendPrefix = opts.sendPrefix || randomBytes(4);
    this.sendCounter = opts.startCounter || 0;
    this.lastRecvCounter = -1;
    this._sendQ = Promise.resolve();
    this._recvQ = Promise.resolve();
  }
  _enqueueSend(fn) {
    const run = this._sendQ.then(fn, fn);
    this._sendQ = run.catch(() => {});
    return run;
  }
  _enqueueRecv(fn) {
    const run = this._recvQ.then(fn, fn);
    this._recvQ = run.catch(() => {});
    return run;
  }
  /// Encrypt control/SMS JSON into an envelope JSON string.
  encryptText(plaintext) {
    return this._enqueueSend(async () => {
      const nonce = nonceFor(this.sendPrefix, this.sendCounter++);
      const ct = await subtle().encrypt(
        { name: 'AES-GCM', iv: nonce, additionalData: aad('c2g', this.deviceId), tagLength: 128 },
        this.keys.c2g, enc.encode(plaintext));
      return JSON.stringify({ type: 'enc', v: 2, d: this.deviceId,
        n: b64encode(nonce), c: b64encode(new Uint8Array(ct)) });
    });
  }
  /// Decrypt an envelope; null on tamper/replay/wrong session.
  decryptText(nonceB64, ctB64) {
    return this._enqueueRecv(async () => {
      try {
        const nonce = b64decode(nonceB64);
        if (nonce.length !== 12) return null;
        const ctr = counterOf(nonce);
        if (ctr <= this.lastRecvCounter) return null; // replay / stale
        const pt = await subtle().decrypt(
          { name: 'AES-GCM', iv: nonce, additionalData: aad('g2c', this.deviceId), tagLength: 128 },
          this.keys.g2c, b64decode(ctB64));
        this.lastRecvCounter = ctr;
        return dec.decode(pt);
      } catch (e) { return null; }
    });
  }
  /// Binary audio frame: "SR2A" + idLen + deviceId + nonce + ct.
  encryptAudio(frame) {
    return this._enqueueSend(async () => {
      const nonce = nonceFor(this.sendPrefix, this.sendCounter++);
      const ct = new Uint8Array(await subtle().encrypt(
        { name: 'AES-GCM', iv: nonce, additionalData: aad('c2g', this.deviceId), tagLength: 128 },
        this.keys.c2g, frame));
      const id = enc.encode(this.deviceId);
      const out = new Uint8Array(5 + id.length + 12 + ct.length);
      out.set(enc.encode('SR2A'), 0);
      out[4] = id.length;
      out.set(id, 5);
      out.set(nonce, 5 + id.length);
      out.set(ct, 5 + id.length + 12);
      return out;
    });
  }
  /// Decrypt an SR2A frame addressed to us; null otherwise.
  decryptAudio(frame) {
    return this._enqueueRecv(async () => {
      try {
        const f = new Uint8Array(frame);
        if (f.length < 5 + 12 + 16) return null;
        if (dec.decode(f.subarray(0, 4)) !== 'SR2A') return null;
        const idLen = f[4];
        if (f.length < 5 + idLen + 12 + 16) return null;
        const id = dec.decode(f.subarray(5, 5 + idLen));
        if (id !== this.deviceId) return null; // another device's copy
        const nonce = f.subarray(5 + idLen, 5 + idLen + 12);
        const ctr = counterOf(nonce);
        if (ctr <= this.lastRecvCounter) return null;
        const pt = await subtle().decrypt(
          { name: 'AES-GCM', iv: nonce, additionalData: aad('g2c', this.deviceId), tagLength: 128 },
          this.keys.g2c, f.subarray(5 + idLen + 12));
        this.lastRecvCounter = ctr;
        return new Uint8Array(pt);
      } catch (e) { return null; }
    });
  }
}

/// Parse a gateway pairing QR payload:
/// simrelay://pair?code=ABCD2345&host=192.168.1.5&relay=wss://...&s=<secret>
/// Returns {code, host, relay, secret} or null.
export function parsePairingPayload(text) {
  try {
    const u = new URL(String(text || '').trim());
    if (u.protocol !== 'simrelay:' || u.hostname !== 'pair') return null;
    const code = (u.searchParams.get('code') || '').trim().toUpperCase();
    if (!code) return null;
    return {
      code,
      host: (u.searchParams.get('host') || '').trim(),
      relay: (u.searchParams.get('relay') || '').trim(),
      secret: (u.searchParams.get('s') || '').trim(),
    };
  } catch (e) { return null; }
}

/// Exponential backoff with full jitter — same formula as the apps.
export const Backoff = {
  ceilingMs(attempt) {
    return Math.min(30000, 1000 * 2 ** Math.min(Math.max(attempt, 0), 10));
  },
  delayMs(attempt, rand) {
    const c = Backoff.ceilingMs(attempt);
    return Math.floor(c / 2 + Math.min(Math.max(rand, 0), 0.999999) * (c / 2));
  },
};
