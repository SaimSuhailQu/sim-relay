# SIM Relay
Use your SIM number on a non-PTA iPhone — or in any browser — through a
PTA-approved Android phone (Galaxy S8) holding the SIM. The SIM stays in
the gateway phone: lawful relay, no IMEI tricks, the handset never
registers on the mobile network.

**Current release: v1.6.5** (update gateway APK + iPhone client together;
protocol v2, end-to-end encrypted).

## Pieces
- `android-gateway/` — Kotlin gateway app for the S8: holds the SIM,
  relays calls/SMS/contacts/call log, streams call audio, enforces smart
  rules even while every handset is offline.
- `ios-client/` — Flutter iPhone app (ASCII waves / Noir Graphite):
  Recents, Contacts (Favourites starred section on top), Keypad,
  Messages, Settings, floating
  status pill + pill dock.
- `web/` — browser handset (v1.6.0): dialer, incoming ring, SMS,
  contacts/recents, WebAudio call audio, same protocol v2 encryption
  (WebCrypto). Live at **https://saimsuhailqu.github.io/sim-relay-source/**
  — works on PC and on the iPhone 7 (Linux browser). No install.
- `relay-cloudflare/` — internet relay on Cloudflare Workers (free,
  always-on, TLS). Deployed: `wss://sim-relay.saimsuhailqu.workers.dev`
  (prefilled in both apps). Since v1.6.0 the Worker also serves the web
  client as static assets on its next deploy, so
  `https://sim-relay.saimsuhailqu.workers.dev/` becomes the same browser
  handset and `/health` is the plain-text probe.
- `iphone7-gateway/` — experimental rootless iPhone 7 gateway (tweak +
  Python protocol v2 bridge): same calls/audio relay, no S8 needed.
  See `iphone7-gateway/README.md`; the tweak is untested.
- `relay/` — optional self-hosted Node relay (same wire protocol).
- `tests/` — protocol v2 vectors (Node reference + web module), asserted
  in CI against the Kotlin and Dart mirrors byte-for-byte.

## Install
1. **Gateway (S8):** install `sim-relay-gateway.apk`, open it, follow the
   first-run wizard: grant ALL permissions (SMS, phone, contacts, call
   log, microphone), tap **"Set as default phone app"** and accept
   (Android only lets the default phone app answer/reject/end calls and
   send real DTMF; without it end-call is refused silently), set the
   call-control PIN, allow battery exemption + disable Samsung battery
   optimisation. Keep the S8 charged, SIM in, Wi-Fi/data on. Note: as
   default phone app, incoming calls show the gateway screen on the S8
   instead of Samsung's call screen.
2. **iPhone:** SideStore → Sources → + → paste
   `https://raw.githubusercontent.com/SaimSuhailQu/sim-relay-source/main/source.json`
   → Add Source → SIM Relay → Install (7-day refresh; updates appear
   automatically). This repo is private, so the source JSON, icon, IPA
   and APK are mirrored to the public `SaimSuhailQu/sim-relay-source`
   repo (code stays private). Manual IPA install also works.
3. **Pair:** iPhone Settings → **Scan to pair** and scan the QR on the
   gateway screen. The QR carries the pairing secret that makes the
   encryption strong. Typing the 8-character code + local IP also works
   (code-only pairing, labelled as such until you scan the QR).
   Allow microphone + notifications. Connection mode Auto tries
   same-Wi-Fi first, then falls back to the internet relay by itself;
   the floating pill shows the active path.
4. **Web client:** open https://saimsuhailqu.github.io/sim-relay-source/
   → Pairing tab → scan the gateway QR with the camera, paste the QR
   payload, or type code + secret → Save + connect. Pairing is stored
   only in that browser; use "Forget pairing" on shared computers.
   Microphone needs https (the Pages URL is https) and permission.
   Same-Wi-Fi `ws://` from an https page is blocked by the browser
   (mixed content), so the web client uses the internet relay unless
   the page itself is served over http on your LAN.

## Features
- **Calls:** incoming ring on every paired handset (first answer wins,
  others show "answered on <device>"), answer/reject/end, outgoing dial,
  DTMF, hold/resume, mute, call-waiting swap (when the call allows
  hold, else reject-second with reason), speed dial (long-press 2–9),
  T9 contact search, recents search, call notes, missed-call call-back,
  block list, dual-SIM slot display/selection, optional gateway call
  recording (toggle, consent note, WAV on the S8).
- **SMS:** threads, send + delivery status, OTPs (+ optional auto-copy),
  MMS fetch/display best-effort, scheduled SMS, templates, conversation
  export, spam keyword folder.
- **Smart rules (gateway-enforced):** auto-reply when busy/silent
  (custom text, per-number cooldown, never VIP/blocked/short codes),
  silent hours with VIP bypass, shop-mode missed-customer call-back
  queue, low-battery + signal-loss alerts.
- **Second gateway / line (v1.6.0):** the iPhone stores multiple
  gateways (name, code, local IP, relay, own pairing secret) and
  switches the active line in Settings → Gateways or the pill's switch
  button. Switching clears the old line's contacts/SMS/call state so
  nothing bleeds across. One line is active at a time — no simultaneous
  dual-ring. The gateway app is unchanged.
- **Web client (v1.6.0):** full browser handset — keypad, ring UI with
  answer/reject/end/DTMF/mute/hold, SMS threads + send, contacts,
  recents, ringtone + vibration, notifications, ASCII/Noir theme.
  Audio is 16 kHz PCM16, 20 ms frames, encrypted exactly like the
  iPhone client.
- **Polish (v1.6.0):** first-run onboarding wizard on both apps,
  haptics, ringtone/vibration options (sound+vibrate / vibrate only /
  silent), accessibility labels, empty states, update checker (reads
  the SideStore source), About screen, theme audit against the
  ASCII/Noir tokens.
- **Floating pill:** capsule, frosted blur, translucent Noir Graphite
  over the ASCII waves, always visible. Idle: active line, path,
  gateway battery, latency (+ line-switch button when >1 gateway).
  Minimised call: caller + live duration, tap to return. The gateway
  has an equivalent in-app pill (never answers/ends; lock intact).

## Security
- **End-to-end AES-256-GCM** for control, SMS and audio (protocol v2).
  Session keys are HKDF-SHA256 derived from the pairing code + QR
  pairing secret, per-session salts from both sides, separate keys per
  direction, counter nonces, AAD binds direction + device, replayed
  counters rejected. The internet relay only forwards ciphertext.
  Code-only pairing is weaker (relay room name = code, so code-only
  keys are relay-derivable) — scan/paste the QR for strong encryption.
  The web client's crypto is verified against the same vectors in CI.
- **S8 call-control lock** (default ON, PIN): nobody holding the
  gateway can answer/end a call the handset is handling; temporary
  unlock auto re-locks. PIN lockout with doubling backoff. Pairing
  rotation (new code + secret kills the old instantly), per-device
  revoke, audit log, privacy blur in the iOS app switcher.
- **Biometric Settings lock (v1.6.0, optional):** Face/Touch ID with
  device-passcode fallback gates the iPhone Settings tab. No
  entitlement needed, safe sideloaded; if biometrics/passcode are
  unavailable the gate disables itself rather than locking you out.
- **Certificate pinning: deliberately skipped.** The relay runs on
  Cloudflare `workers.dev`, whose certificates rotate on Cloudflare's
  schedule and are shared infrastructure — a pinned SPKI hash would
  break the relay on rotation with no warning. It would also add
  little: call/SMS/audio content is already end-to-end encrypted, so a
  TLS-intercepting relay sees only ciphertext plus the room name (the
  pairing code). Revisit if the relay moves to a custom domain with a
  controlled certificate.
- Mixed old/new versions refuse plaintext plainly with an upgrade
  message — always update both sides together.

## Honest limits
- **Force-quit stops incoming rings.** Sideloaded apps cannot use VoIP
  push (PushKit needs a paid Apple developer account). Backgrounded
  with keepalive ON (default) rings fine; swipe-away does not. The web
  client likewise needs its tab open.
- Call-audio capture depends on the gateway's audio HAL. If silent,
  switch gateway audio mode to Speaker pickup (acoustic speaker+mic)
  and keep the S8 nearby. Device test decides.
- **Call privacy:** only the handset that answered/dialled receives
  call audio (downlink is sent to that device only, encrypted; no
  owner = sent to nobody; non-owner uplink is dropped). In Normal
  (default) pickup the S8 speakerphone is forced OFF and the telecom
  route is forced to earpiece at ACTIVE and on route changes, so the
  conversation is not audible on the S8 speaker. **Speaker pickup is
  NOT private** — people near the S8 can hear; it is an explicit
  opt-in for silent-audio cases only. Honest limit: Android gives no
  safe way to mute the S8 mic or lower `STREAM_VOICE_CALL` volume
  without risking the relayed uplink/capture (telecom mute IS the
  call mute), so earpiece route is the quietest Android allows —
  keep the S8 pocketed/locked during calls. Samsung "Call & text on
  other devices" can silence the phone completely because it is a
  privileged Samsung-account system service inside the telephony
  stack with its own virtual audio path to the other Galaxy device;
  a third-party InCallService only gets the real routes Android
  lists as supported (earpiece/speaker, plus Bluetooth/wired only
  when such a device is actually connected), so there is no fake
  silent route to select — requesting an absent Bluetooth/wired
  route is ignored or falls back, and forcing Bluetooth SCO risks
  breaking call-audio capture/uplink. Diagnostics log the supported
  routes the S8 actually offers each call.
- USSD codes and emergency calls do not relay. DTMF is generated on the
  gateway and may not inject into every call.
- One gateway line active at a time on the iPhone; the web client pairs
  to one gateway per browser profile.
- MMS is best-effort (Android gives the WAP-push only to the default
  SMS app; if the provider hides it, MMS is notify-only and the
  gateway log says why).

## Web client hosting / deploy
- **Live now:** GitHub Pages from the public mirror repo
  (`docs/index.html` + `docs/protocol.mjs` in
  `SaimSuhailQu/sim-relay-source`) →
  https://saimsuhailqu.github.io/sim-relay-source/
  The page contains no secrets; your pairing secret is entered by you
  and stored only in your browser.
- **On the relay Worker (next deploy):** `relay-cloudflare/` already
  carries the static-assets config (`[assets] directory = "../web"`,
  `run_worker_first = true`, `/health` probe). Deploy with
  `cd relay-cloudflare && npm install && npx wrangler login && npm run deploy`
  (or give Muse a Cloudflare token via the secure page — never in
  chat). After that, `https://sim-relay.saimsuhailqu.workers.dev/` is
  the web client and the `wss://` relay is unchanged. Verified locally
  with `npm test` (worker + assets + room routing).
- **Self-host:** serve `web/` from any static https host, or
  `python3 -m http.server --directory web` on your LAN (http enables
  same-Wi-Fi `ws://` local mode; microphone then needs a secure
  context, so https is preferred).

## Release process
Every release: full tests green on the exact commit in CI before
tagging; tag `vX.Y.Z`; verify signed APK (icon + signature) and IPA;
mirror IPA + APK + updated `source.json` (+ web `docs/` copy) to
`SaimSuhailQu/sim-relay-source`; verify unauthenticated downloads and
the live web URL. Never install v1.1.4 (broken CI icon check) or
v1.3.3 (superseded same hour).
