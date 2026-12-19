# Internet relay on Cloudflare Workers (free)

Same relay as `../relay/` (Node), adapted to Cloudflare Workers so it runs
free, always-on, with TLS included — no VPS, no port forwarding, nothing to
keep awake. One Durable Object per pairing-code room (WebSocket Hibernation
API: idle rooms cost nothing). Wire-compatible with the current apps: they
only need the `wss://` URL entered; no app update required.

Protocol: `wss://<host>/?room=<8-char pairing code>&role=gateway|client`.
One gateway + many iPhone clients per room; gateway messages broadcast to
all clients, client messages go to the gateway; JSON + binary audio frames
forwarded verbatim, nothing stored or logged. Audio passes through
Cloudflare in real time — it is your own Worker on your own account.

## Deploy — option A: Muse deploys it for you (easiest)
1. Create a free account at https://dash.cloudflare.com/sign-up (email +
   password, verify email). No card needed for the free Workers plan.
2. In Cloudflare: profile icon (top right) → My Profile → API Tokens →
   Create Token → use template **"Edit Cloudflare Workers"** → Continue →
   Create Token. Copy the token.
3. Give the token to Muse through the secure credential page Muse sends
   you — **never paste it in chat**.
4. Muse runs the deploy and sends back your relay URL, like
   `wss://sim-relay.<your-subdomain>.workers.dev`. You can delete the token
   in Cloudflare afterwards; the relay keeps running without it.

## Deploy — option B: yourself, from a computer
1. Free Cloudflare account (above).
2. Install Node.js, then in this folder:
   `npm install && npx wrangler login && npm run deploy`
   (browser opens to approve; first deploy asks you to pick your
   `*.workers.dev` subdomain).
3. Wrangler prints the URL: `https://sim-relay.<your-subdomain>.workers.dev`.

## Use it
Enter the same URL with `wss://` in both apps:
- S8 gateway: "Internet relay URL" field → Save relay URL + restart service.
- iPhone: Settings → Internet relay URL → mode Internet → Save + connect.
Format: `wss://sim-relay.<your-subdomain>.workers.dev` (no path, no room —
the apps append `/?room=<pairing code>&role=...` themselves).
Then turn iPhone Wi-Fi off (mobile data / other network) and test SMS + call.

Free-plan notes: 100,000 requests/day and Durable Objects included; a relay
for one SIM uses a tiny fraction. WebSocket messages count while a call is
active, still far below limits for personal use.

## Local test
`npm install && npm test` — boots the Worker locally (workerd/miniflare),
joins gateway + 2 clients, exchanges JSON and binary audio frames both ways,
checks room isolation, gateway replacement and bad-room rejection.

## Web client on the same Worker (v1.6.0)
`wrangler.toml` carries static assets from `../web` with
`run_worker_first = true`: after the next `npm run deploy`,
`https://sim-relay.<your-subdomain>.workers.dev/` serves the browser
handset, `/health` returns `sim-relay ok`, and the `wss://` relay is
unchanged (websocket upgrades always hit the Worker code first).
Until that deploy, the web client is live on GitHub Pages:
https://saimsuhailqu.github.io/sim-relay-source/
