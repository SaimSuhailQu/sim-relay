// SIM Relay internet relay: one gateway + MANY clients per room (pairing code).
// Gateway messages routed only to the addressed device (enc JSON "d" /
// SR2A audio id) when the client connected with &d=<deviceId>; legacy
// untagged clients still receive and filter client-side. Client messages
// go to the gateway.
// JSON text and binary audio frames forwarded verbatim. No audio stored or logged.
// Run behind TLS (wss) in production: put behind Caddy/nginx or use a host with HTTPS.
const { WebSocketServer } = require('ws');
const http = require('http');
const port = process.env.PORT || 8080;
const server = http.createServer((req, res) => { res.writeHead(200); res.end('sim-relay ok'); });
const wss = new WebSocketServer({ server });
const rooms = new Map(); // room -> {gateway, clients:Set}
wss.on('connection', (ws, req) => {
  const u = new URL(req.url, 'http://x');
  const room = u.searchParams.get('room') || '';
  const role = u.searchParams.get('role') || '';
  if (!/^[A-Z2-9]{8}$/.test(room) || !['gateway', 'client'].includes(role)) { ws.close(1008, 'bad room/role'); return; }
  if (!rooms.has(room)) rooms.set(room, { gateway: null, clients: new Set() });
  const r = rooms.get(room);
  if (role === 'gateway') {
    if (r.gateway) try { r.gateway.close(1012, 'replaced'); } catch (e) {}
    r.gateway = ws;
  } else {
    const dev = u.searchParams.get('d') || '';
    ws.deviceId = /^[A-Za-z0-9_-]{1,64}$/.test(dev) ? dev : null;
    r.clients.add(ws); // additional devices join without unpairing existing ones
  }
  ws.isAlive = true;
  ws.on('pong', () => { ws.isAlive = true; });
  ws.on('message', (data, isBinary) => {
    if (role === 'gateway') {
      let target = null;
      try {
        if (!isBinary) { const o = JSON.parse(data.toString()); if (typeof o.d === 'string' && o.d) target = o.d; }
        else if (data.length > 5 && data.toString('ascii', 0, 4) === 'SR2A') {
          const len = data[4];
          if (len > 0 && data.length >= 5 + len) target = data.toString('utf8', 5, 5 + len);
        }
      } catch (e) { /* unaddressed: broadcast */ }
      r.clients.forEach(c => {
        if (target && c.deviceId && c.deviceId !== target) return; // other phone's frame
        if (c.readyState === 1) c.send(data, { binary: isBinary });
      });
    } else if (r.gateway && r.gateway.readyState === 1) {
      r.gateway.send(data, { binary: isBinary });
    }
  });
  ws.on('close', () => {
    if (role === 'gateway') { if (r.gateway === ws) r.gateway = null; }
    else r.clients.delete(ws);
    if (!r.gateway && r.clients.size === 0) rooms.delete(room);
  });
});
setInterval(() => wss.clients.forEach(ws => { if (!ws.isAlive) return ws.terminate(); ws.isAlive = false; ws.ping(); }), 30000);
server.listen(port, () => console.log('sim-relay listening on', port));
