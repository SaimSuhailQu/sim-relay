// Protocol v2 reference test (Node). Same vectors asserted in the
// Kotlin unit tests and Dart flutter tests — all three must agree
// byte-for-byte or encrypted sessions will not interoperate.
import crypto from 'node:crypto';
let failures = 0;
const ok = (name, cond) => { console.log((cond ? 'PASS' : 'FAIL') + ' ' + name); if (!cond) failures++; };

function hkdf(ikm, salt, info, len = 32) {
  const prk = crypto.createHmac('sha256', salt.length ? salt : Buffer.alloc(32)).update(ikm).digest();
  let out = Buffer.alloc(0), t = Buffer.alloc(0);
  for (let i = 1; out.length < len; i++) {
    t = crypto.createHmac('sha256', prk).update(Buffer.concat([t, Buffer.from(info), Buffer.from([i])])).digest();
    out = Buffer.concat([out, t]);
  }
  return out.subarray(0, len);
}
function derive(code, secret, gwSalt, clSalt) {
  const master = hkdf(Buffer.from(`${code}:${secret}`), Buffer.concat([gwSalt, clSalt]), 'simrelay-v2-master');
  return { c2g: hkdf(master, Buffer.alloc(0), 'simrelay-v2-c2g'),
           g2c: hkdf(master, Buffer.alloc(0), 'simrelay-v2-g2c') };
}
function enc(key, nonce, aad, pt) {
  const c = crypto.createCipheriv('aes-256-gcm', key, nonce);
  c.setAAD(Buffer.from(aad));
  return Buffer.concat([c.update(pt), c.final(), c.getAuthTag()]);
}
function dec(key, nonce, aad, ct) {
  const d = crypto.createDecipheriv('aes-256-gcm', key, nonce);
  d.setAAD(Buffer.from(aad));
  d.setAuthTag(ct.subarray(ct.length - 16));
  return Buffer.concat([d.update(ct.subarray(0, ct.length - 16)), d.final()]);
}
const gwSalt = Buffer.from('000102030405060708090a0b0c0d0e0f', 'hex');
const clSalt = Buffer.from('101112131415161718191a1b1c1d1e1f', 'hex');
const keys = derive('ABCD2345', '0123456789abcdef0123456789abcdef', gwSalt, clSalt);
ok('c2g key vector', keys.c2g.toString('hex') === 'ab4fc04c5ed3e3e4d1d1b7b766e550316dc424aaf3e6d05d694763be1ae8b6f6');
ok('g2c key vector', keys.g2c.toString('hex') === '28305d9705726e991f79a9d1c51cf01317fbab373442a9ce55a18710c7478e35');
const nonce = Buffer.from('aabbccdd0000000000000001', 'hex');
const ct = enc(keys.c2g, nonce, 'simrelay-v2|c2g|dev-test', Buffer.from('{"type":"ping","deviceId":"dev-test"}'));
ok('AES-GCM vector', ct.toString('base64') === '0Rpo33p9x48F5prM4q3moXndAQfEGcnFWpWjZGCUyg6Pnbwx3YLTDACBuXD+arMd7dvZuv8=');
ok('decrypt round-trip', dec(keys.c2g, nonce, 'simrelay-v2|c2g|dev-test', ct).toString() === '{"type":"ping","deviceId":"dev-test"}');
let tamperThrew = false;
try { const bad = Buffer.from(ct); bad[0] ^= 1; dec(keys.c2g, nonce, 'simrelay-v2|c2g|dev-test', bad); } catch { tamperThrew = true; }
ok('tamper rejected', tamperThrew);
let wrongDirThrew = false;
try { dec(keys.g2c, nonce, 'simrelay-v2|g2c|dev-test', ct); } catch { wrongDirThrew = true; }
ok('wrong direction/key rejected', wrongDirThrew);
// Code-only derivation differs from QR-secret derivation (fallback path).
const codeOnly = derive('ABCD2345', '', gwSalt, clSalt);
ok('code-only keys differ from QR-secret keys', !codeOnly.c2g.equals(keys.c2g));
// Different session salts -> different keys (per-session).
const other = derive('ABCD2345', '0123456789abcdef0123456789abcdef', Buffer.alloc(16, 7), clSalt);
ok('per-session salt changes keys', !other.c2g.equals(keys.c2g));
// Backoff formula mirror.
const ceiling = a => Math.min(30000, 1000 * 2 ** Math.min(a, 10));
ok('backoff ceilings', ceiling(0) === 1000 && ceiling(4) === 16000 && ceiling(5) === 30000 && ceiling(20) === 30000);
// Auth token vector.
ok('auth token vector', crypto.createHash('sha256').update('ABCD2345:deadbeefnonce').digest('hex')
  === '94d0f5571187c0cde4c2d06c8f4d2fc34655c9a03f81b69abad0543cafd813be');
console.log(failures === 0 ? 'ALL PASS' : failures + ' FAILURES');
process.exit(failures === 0 ? 0 : 1);
