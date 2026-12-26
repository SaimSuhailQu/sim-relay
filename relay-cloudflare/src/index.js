// SIM Relay internet relay on Cloudflare Workers + Durable Objects.
// Wire-compatible with relay/server.js (Node) and the v1.2.0 apps:
//   wss://<host>/?room=<8-char pairing code>&role=gateway|client
// One gateway + MANY clients per room. Gateway messages are routed only
// to the addressed device when the frame names one (enc JSON "d" / SR2A
// audio device id) and the client connected with &d=<deviceId>; legacy
// untagged clients still receive (they filter by device id + per-device
// encryption). Unaddressed gateway messages broadcast. Client messages
// go to the gateway. Nothing stored or logged.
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
    // Clients may also tag their device id for targeted routing.
    const dev = url.searchParams.get('d') || '';
    const tags = [role];
    if (role === 'client' && /^[A-Za-z0-9_-]{1,64}$/.test(dev)) tags.push('dev:' + dev);
    this.state.acceptWebSocket(server, tags);
    return new Response(null, { status: 101, webSocket: client });
  }

  roleOf(ws) {
    const tags = this.state.getTags(ws);
    return tags.includes('gateway') ? 'gateway' : 'client';
  }

  targetDevice(message) {
    try {
      if (typeof message === 'string') {
        const o = JSON.parse(message);
        return typeof o.d === 'string' && o.d ? o.d : null;
      }
      const b = new Uint8Array(message);
      if (b.length > 5 && b[0] === 0x53 && b[1] === 0x52 && b[2] === 0x32 && b[3] === 0x41) {
        const len = b[4];
        if (len > 0 && b.length >= 5 + len) {
          return new TextDecoder().decode(b.slice(5, 5 + len));
        }
      }
    } catch (e) { /* unaddressed: broadcast */ }
    return null;
  }

  async webSocketMessage(ws, message) {
    // App-level keepalive: reply to the sender only, never forward.
    // (Protocol ping/pong under hibernation is not guaranteed to
    // answer the gateway, whose watchdog then reconnect-cycled
    // every ~60s and orphaned client internet sessions.)
    if (typeof message === 'string' && message.includes('"sr_ping"')) {
      try {
        if (JSON.parse(message).type === 'sr_ping') {
          ws.send('{"type":"sr_pong"}');
          return;
        }
      } catch (e) { /* fall through to forwarding */ }
    }
    // message is a string (JSON control) or ArrayBuffer (audio frame);
    // forwarded exactly as received, only to the addressed device.
    if (this.roleOf(ws) === 'gateway') {
      const target = this.targetDevice(message);
      for (const c of this.state.getWebSockets('client')) {
        if (target) {
          const devTag = this.state.getTags(c).find(t => t.startsWith('dev:'));
          if (devTag && devTag !== 'dev:' + target) continue; // other phone's frame
        }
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
