// Web client protocol v2 test — imports the EXACT module the browser
// page loads (web/protocol.mjs, WebCrypto) and asserts the shared
// cross-platform vectors (same values as tests/protocol.test.mjs,
// Kotlin unit tests and Dart flutter tests).
import { deriveKeyBytes, deriveKeys, SimSession, sha256Hex,
         parsePairingPayload, Backoff, hex, b64encode, b64decode }
  from '../web/protocol.mjs';

let failures = 0;
const ok = (name, cond) => { console.log((cond ? 'PASS' : 'FAIL') + ' ' + name); if (!cond) failures++; };
const fromHex = (h) => Uint8Array.from(h.match(/../g), (x) => parseInt(x, 16));

const gwSalt = fromHex('000102030405060708090a0b0c0d0e0f');
const clSalt = fromHex('101112131415161718191a1b1c1d1e1f');
const raw = await deriveKeyBytes('ABCD2345', '0123456789abcdef0123456789abcdef', gwSalt, clSalt);
ok('web c2g key vector', hex(raw.c2g) === 'ab4fc04c5ed3e3e4d1d1b7b766e550316dc424aaf3e6d05d694763be1ae8b6f6');
ok('web g2c key vector', hex(raw.g2c) === '28305d9705726e991f79a9d1c51cf01317fbab373442a9ce55a18710c7478e35');

// AES-GCM envelope vector: prefix aabbccdd, counter 1, AAD c2g/dev-test.
const keys = await deriveKeys('ABCD2345', '0123456789abcdef0123456789abcdef', gwSalt, clSalt);
const client = new SimSession('dev-test', keys,
  { sendPrefix: fromHex('aabbccdd'), startCounter: 1 });
const env = JSON.parse(await client.encryptText('{"type":"ping","deviceId":"dev-test"}'));
ok('web AES-GCM vector', env.c === '0Rpo33p9x48F5prM4q3moXndAQfEGcnFWpWjZGCUyg6Pnbwx3YLTDACBuXD+arMd7dvZuv8=');
ok('web envelope shape', env.type === 'enc' && env.v === 2 && env.d === 'dev-test' &&
   hex(b64decode(env.n)) === 'aabbccdd0000000000000001');

// Gateway -> client direction: build a g2c envelope with the raw key
// through WebCrypto here, decrypt it with the client session.
const subtle = globalThis.crypto.subtle;
const g2cKey = await subtle.importKey('raw', raw.g2c, { name: 'AES-GCM' }, false, ['encrypt']);
const nonce = fromHex('112233440000000000000007');
const ct = new Uint8Array(await subtle.encrypt(
  { name: 'AES-GCM', iv: nonce,
    additionalData: new TextEncoder().encode('simrelay-v2|g2c|dev-test'), tagLength: 128 },
  g2cKey, new TextEncoder().encode('{"type":"auth_ok"}')));
const client2 = new SimSession('dev-test', keys);
ok('web decrypts gateway g2c envelope',
   (await client2.decryptText(b64encode(nonce), b64encode(ct))) === '{"type":"auth_ok"}');
ok('web replay rejected',
   (await client2.decryptText(b64encode(nonce), b64encode(ct))) === null);
const bad = new Uint8Array(ct); bad[0] ^= 1;
const nonce2 = fromHex('112233440000000000000008');
ok('web tamper rejected',
   (await client2.decryptText(b64encode(nonce2), b64encode(bad))) === null);

// Audio SR2A frame: header shape + decrypt with raw c2g key.
const frame = new Uint8Array(640).fill(7);
const wire = await client.encryptAudio(frame);
ok('web SR2A header', new TextDecoder().decode(wire.subarray(0, 4)) === 'SR2A' &&
   wire[4] === 8 && new TextDecoder().decode(wire.subarray(5, 13)) === 'dev-test');
const c2gKey = await subtle.importKey('raw', raw.c2g, { name: 'AES-GCM' }, false, ['decrypt']);
const pt = new Uint8Array(await subtle.decrypt(
  { name: 'AES-GCM', iv: wire.subarray(13, 25),
    additionalData: new TextEncoder().encode('simrelay-v2|c2g|dev-test'), tagLength: 128 },
  c2gKey, wire.subarray(25)));
ok('web SR2A audio decrypts gateway-side', pt.length === 640 && pt.every((x) => x === 7));
ok('web SR2A other-device copy ignored',
   (await new SimSession('dev-other', keys).decryptAudio(wire)) === null);

// Auth token + QR payload + backoff + code-only difference.
ok('web auth token vector',
   (await sha256Hex('ABCD2345:deadbeefnonce')) ===
   '94d0f5571187c0cde4c2d06c8f4d2fc34655c9a03f81b69abad0543cafd813be');
const qr = parsePairingPayload(
  'simrelay://pair?code=abcd2345&host=192.168.1.5&relay=' +
  encodeURIComponent('wss://sim-relay.saimsuhailqu.workers.dev') + '&s=0123abcd');
ok('web QR payload parse', qr && qr.code === 'ABCD2345' && qr.host === '192.168.1.5' &&
   qr.relay === 'wss://sim-relay.saimsuhailqu.workers.dev' && qr.secret === '0123abcd');
ok('web QR payload rejects junk', parsePairingPayload('https://example.com') === null &&
   parsePairingPayload('') === null);
const codeOnly = await deriveKeyBytes('ABCD2345', '', gwSalt, clSalt);
ok('web code-only keys differ from QR-secret keys', hex(codeOnly.c2g) !== hex(raw.c2g));
ok('web backoff ceilings', Backoff.ceilingMs(0) === 1000 &&
   Backoff.ceilingMs(4) === 16000 && Backoff.ceilingMs(20) === 30000);

console.log(failures === 0 ? 'ALL PASS' : failures + ' FAILURES');
process.exit(failures === 0 ? 0 : 1);
