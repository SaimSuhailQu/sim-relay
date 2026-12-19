# Internet relay server
Forwards messages/audio between your S8 gateway and iPhone when they are not on the same Wi-Fi.
Deploy anywhere Node runs with a public HTTPS/WSS endpoint (small VPS, Fly.io, Railway, Render):
`npm install && PORT=8080 npm start`, then put TLS in front (Caddy reverse_proxy is easiest)
so phones connect to `wss://your-host`. Enter that URL in both apps (gateway: relay URL field;
iPhone: Settings → Internet relay URL). Room = pairing code; one gateway + many clients per room.
Prefer free always-on hosting? Use `../relay-cloudflare/` (Cloudflare Workers) instead — same protocol.
Audio passes through this server in real time — host it somewhere you trust (your own VPS best).
