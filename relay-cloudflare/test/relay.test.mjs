// Local test: boots `wrangler dev` (miniflare/workerd), joins one gateway +
// two clients to a room, exchanges JSON + a binary audio frame both ways,
// checks gateway replacement and bad-room rejection.
import { spawn } from 'node:child_process';

const PORT = 8799;
const base = `ws://127.0.0.1:${PORT}`;
const room = 'TEST2345';
let failures = 0;
const ok = (name, cond) => { console.log((cond ? 'PASS' : 'FAIL') + ' ' + name); if (!cond) failures++; };

const proc = spawn('npx', ['wrangler', 'dev', '--local', '--port', String(PORT), '--ip', '127.0.0.1'],
  { cwd: new URL('..', import.meta.url).pathname, stdio: ['ignore', 'pipe', 'pipe'] });
let log = '';
proc.stdout.on('data', d => { log += d; });
proc.stderr.on('data', d => { log += d; });

const sleep = ms => new Promise(r => setTimeout(r, ms));
async function waitReady() {
  for (let i = 0; i < 120; i++) {
    try { const r = await fetch(`http://127.0.0.1:${PORT}/health`); if ((await r.text()).includes('sim-relay ok')) return true; } catch {}
    await sleep(500);
  }
  return false;
}
function connect(role, rm = room, dev = '') {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(`${base}/?room=${rm}&role=${role}${dev ? '&d=' + dev : ''}`);
    ws.binaryType = 'arraybuffer';
    ws.msgs = [];
    ws.waiters = [];
    ws.onmessage = ev => { ws.msgs.push(ev.data); ws.waiters.splice(0).forEach(w => w()); };
    ws.onopen = () => resolve(ws);
    ws.onerror = e => reject(new Error('ws error ' + role));
    setTimeout(() => reject(new Error('ws timeout ' + role)), 10000);
  });
}
async function waitMsg(ws, pred, ms = 5000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) {
    const m = ws.msgs.find(pred);
    if (m !== undefined) return m;
    await new Promise(r => { ws.waiters.push(r); setTimeout(r, 200); });
  }
  return undefined;
}

try {
  ok('worker boots, health endpoint', await waitReady());
  // v1.6.0: web client static assets served by the same Worker.
  const page = await (await fetch(`http://127.0.0.1:${PORT}/`)).text();
  ok('web client page served at /', page.includes('SIM Relay') && page.includes('protocol.mjs'));
  const proto = await (await fetch(`http://127.0.0.1:${PORT}/protocol.mjs`)).text();
  ok('web protocol module served', proto.includes('simrelay-v2-master'));
  const gw = await connect('gateway');
  const c1 = await connect('client');
  const c2 = await connect('client');
  ok('gateway + 2 clients joined room', true);

  gw.send(JSON.stringify({ type: 'incoming_call', number: '03001234567' }));
  const got1 = await waitMsg(c1, m => typeof m === 'string' && m.includes('incoming_call'));
  const got2 = await waitMsg(c2, m => typeof m === 'string' && m.includes('incoming_call'));
  ok('gateway JSON broadcast to both clients', !!got1 && !!got2);

  c1.send(JSON.stringify({ type: 'answer' }));
  const ans = await waitMsg(gw, m => typeof m === 'string' && m.includes('"answer"'));
  ok('client JSON forwarded to gateway', !!ans);

  const frame = new Uint8Array([0x01, 0x02, 0x7f, 0x80, 0xff, 0x00]);
  gw.send(frame);
  const bin = await waitMsg(c2, m => m instanceof ArrayBuffer);
  ok('binary audio frame gateway->client verbatim',
    !!bin && [...new Uint8Array(bin)].join(',') === [...frame].join(','));

  c2.send(new Uint8Array([9, 8, 7]));
  const up = await waitMsg(gw, m => m instanceof ArrayBuffer);
  ok('binary audio frame client->gateway verbatim',
    !!up && [...new Uint8Array(up)].join(',') === '9,8,7');

  // Room isolation: other room hears nothing.
  const other = await connect('client', 'ZZZZ9999');
  gw.send(JSON.stringify({ type: 'sms', body: 'secret' }));
  await sleep(600);
  ok('other room isolated', other.msgs.length === 0);
  other.close();

  // Gateway replacement: second gateway kicks the first (1012).
  const closed = new Promise(r => { gw.onclose = ev => r(ev.code); });
  const gw2 = await connect('gateway');
  ok('second gateway replaces first (1012)', (await Promise.race([closed, sleep(3000).then(() => 0)])) === 1012);
  c1.send(JSON.stringify({ type: 'hangup' }));
  ok('clients keep working with new gateway',
    !!(await waitMsg(gw2, m => typeof m === 'string' && m.includes('hangup'))));

  // Targeted routing: addressed frames reach only that device.
  const t1 = await connect('client', 'ROOM2345', 'dev-xs');
  const t2 = await connect('client', 'ROOM2345', 'dev-15pro');
  const gwA = await connect('gateway', 'ROOM2345');
  const gwB = await connect('gateway', 'ROOM6789');
  const cB = await connect('client', 'ROOM6789', 'dev-xs');
  gwA.send(JSON.stringify({ type: 'enc', d: 'dev-xs', c: 'for-xs' }));
  ok('enc frame routed to addressed client only',
    !!(await waitMsg(t1, m => typeof m === 'string' && m.includes('for-xs'))));
  await sleep(400);
  ok('other client in room gets no addressed frame',
    !t2.msgs.some(m => typeof m === 'string' && m.includes('for-xs')));
  const dev = Buffer.from('dev-15pro');
  const audio = Buffer.concat([Buffer.from('SR2A'), Buffer.from([dev.length]), dev,
    Buffer.alloc(28, 7)]);
  gwA.send(audio);
  ok('SR2A audio routed to addressed client only',
    !!(await waitMsg(t2, m => m instanceof ArrayBuffer)));
  await sleep(400);
  ok('other client gets no addressed audio',
    !t1.msgs.some(m => m instanceof ArrayBuffer));
  gwA.send(JSON.stringify({ type: 'enc', d: 'dev-xs', c: 'room-a-only' }));
  await sleep(500);
  ok('second gateway room isolated (same device id, other room)',
    !cB.msgs.some(m => typeof m === 'string' && m.includes('room-a-only')));
  gwB.send(JSON.stringify({ type: 'enc', d: 'dev-xs', c: 'room-b-only' }));
  ok('second gateway reaches its own room client',
    !!(await waitMsg(cB, m => typeof m === 'string' && m.includes('room-b-only'))));
  await sleep(400);
  ok('first gateway room gets nothing from second gateway',
    !t1.msgs.some(m => typeof m === 'string' && m.includes('room-b-only')));
  t1.close(); t2.close(); gwA.close(); gwB.close(); cB.close();

  // App-level keepalive: sr_ping answered to sender only, not forwarded.
  gw2.send(JSON.stringify({ type: 'sr_ping' }));
  ok('sr_ping answered sr_pong to gateway',
    !!(await waitMsg(gw2, m => typeof m === 'string' && m.includes('sr_pong'))));
  await sleep(400);
  ok('sr_ping not forwarded to clients',
    !c1.msgs.some(m => typeof m === 'string' && m.includes('sr_ping')));

  // Bad room rejected.
  let rejected = false;
  try { await connect('client', 'bad'); } catch { rejected = true; }
  ok('bad room code rejected', rejected);

  gw2.close(); c1.close(); c2.close();
} catch (e) {
  console.log('ERROR', e.message); failures++;
  console.log(log.slice(-2000));
} finally {
  proc.kill('SIGTERM');
}
console.log(failures === 0 ? 'ALL PASS' : failures + ' FAILURES');
process.exit(failures === 0 ? 0 : 1);
