// SIM Relay internet relay on Cloudflare Workers + Durable Objects.
// Wire-compatible with relay/server.js (Node) and the v1.2.0 apps:
//   wss://<host>/?room=<8-char pairing code>&role=gateway|client
// One gateway + MANY clients per room. Gateway messages broadcast to every
// client; client messages go to the gateway. JSON text and binary audio
// frames forwarded verbatim. Nothing stored or logged.
// Uses the WebSocket Hibernation API so idle rooms cost nothing on the
// free plan; the Durable Object wakes only when a message arrives.

const ROOM_RE = /^[A-Z2-9]{8}$/;

export class RelayRoom {
  constructor(state) {
    this.state = state;
  }

  async fetch(request) {
    const url = new URL(request.url);
    const role = url.searchParams.get('role') || '';
    if (!['gateway', 'client'].includes(role)) {
      return new Response('bad role', { status: 400 });
    }
    if (request.headers.get('Upgrade') !== 'websocket') {
      return new Response('expected websocket', { status: 426 });
    }

    // One gateway per room: a new gateway replaces the old connection
    // (same behaviour as the Node relay, close code 1012).
    if (role === 'gateway') {
      for (const ws of this.state.getWebSockets('gateway')) {
        try { ws.close(1012, 'replaced'); } catch (e) { /* already gone */ }
      }
    }

    const pair = new WebSocketPair();
    const [client, server] = Object.values(pair);
    // Tag with the role so hibernated sockets can be told apart on wake.
    this.state.acceptWebSocket(server, [role]);
    return new Response(null, { status: 101, webSocket: client });
  }

  roleOf(ws) {
    const tags = this.state.getTags(ws);
    return tags.includes('gateway') ? 'gateway' : 'client';
  }

  async webSocketMessage(ws, message) {
    // message is a string (JSON control) or ArrayBuffer (audio frame);
    // forwarded exactly as received.
    if (this.roleOf(ws) === 'gateway') {
      for (const c of this.state.getWebSockets('client')) {
        try { c.send(message); } catch (e) { /* client vanished */ }
      }
    } else {
      for (const g of this.state.getWebSockets('gateway')) {
        try { g.send(message); } catch (e) { /* gateway vanished */ }
      }
    }
  }

  async webSocketClose(ws, code, reason) {
    // Hibernation API: closing is handled by the runtime; just make sure
    // our side is closed so the socket leaves the room promptly.
    try { ws.close(code, reason); } catch (e) { /* already closed */ }
  }

  async webSocketError(ws) {
    try { ws.close(1011, 'error'); } catch (e) { /* already closed */ }
  }
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (request.headers.get('Upgrade') !== 'websocket') {
      // v1.6.0: the same Worker also hosts the web client (static
      // assets from ../web) so https://<host>/ is a browser handset
      // and wss://<host>/?room=.. stays the relay. run_worker_first
      // guarantees websocket upgrades reach this code, never the
      // asset handler. Without the ASSETS binding (older deploys)
      // behaviour is unchanged. /health is the plain-text probe.
      if (url.pathname === '/health') {
        return new Response('sim-relay ok', { status: 200 });
      }
      if (env.ASSETS) return env.ASSETS.fetch(request);
      return new Response('sim-relay ok', { status: 200 });
    }
    const room = url.searchParams.get('room') || '';
    const role = url.searchParams.get('role') || '';
    if (!ROOM_RE.test(room) || !['gateway', 'client'].includes(role)) {
      return new Response('bad room/role', { status: 400 });
    }
    // One Durable Object per pairing-code room.
    const id = env.ROOMS.idFromName(room);
    const stub = env.ROOMS.get(id);
    return stub.fetch(request);
  },
};
