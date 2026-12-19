// SIM Relay internet relay: pairs one gateway + one client per room (pairing code),
// forwards JSON text and binary audio frames verbatim. No audio is stored or logged.
// Run behind TLS (wss) in production: put behind Caddy/nginx or use a host with HTTPS.
const { WebSocketServer } = require('ws');
const http = require('http');
const port = process.env.PORT || 8080;
const server = http.createServer((req, res) => { res.writeHead(200); res.end('sim-relay ok'); });
const wss = new WebSocketServer({ server });
const rooms = new Map(); // room -> {gateway, client}
wss.on('connection', (ws, req) => {
  const u = new URL(req.url, 'http://x');
  const room = u.searchParams.get('room') || '';
  const role = u.searchParams.get('role') || '';
  if (!/^[A-Z2-9]{8}$/.test(room) || !['gateway', 'client'].includes(role)) { ws.close(1008, 'bad room/role'); return; }
  if (!rooms.has(room)) rooms.set(room, {});
  const r = rooms.get(room);
  if (r[role]) try { r[role].close(1012, 'replaced'); } catch (e) {}
  r[role] = ws; ws.isAlive = true;
  ws.on('pong', () => { ws.isAlive = true; });
  ws.on('message', (data, isBinary) => {
    const peer = role === 'gateway' ? r.client : r.gateway;
    if (peer && peer.readyState === 1) peer.send(data, { binary: isBinary });
  });
  ws.on('close', () => { if (r[role] === ws) delete r[role]; if (!r.gateway && !r.client) rooms.delete(room); });
});
setInterval(() => wss.clients.forEach(ws => { if (!ws.isAlive) return ws.terminate(); ws.isAlive = false; ws.ping(); }), 30000);
server.listen(port, () => console.log('sim-relay listening on', port));
