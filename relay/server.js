// SIM Relay internet relay: one gateway + MANY clients per room (pairing code).
// Gateway messages broadcast to every client; client messages go to the gateway.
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
    r.clients.add(ws); // additional devices join without unpairing existing ones
  }
  ws.isAlive = true;
  ws.on('pong', () => { ws.isAlive = true; });
  ws.on('message', (data, isBinary) => {
    if (role === 'gateway') {
      r.clients.forEach(c => { if (c.readyState === 1) c.send(data, { binary: isBinary }); });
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
