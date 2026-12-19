# SIM Relay
Use your SIM number on a non-PTA iPhone through a PTA-approved Android phone (Galaxy S8).
SIM stays in the S8 — lawful relay, no IMEI tricks, iPhone never registers on the network.

## Pieces
- `android-gateway/` — Kotlin app for the S8: holds SIM, relays calls/SMS/contacts/call log, streams call audio.
- `ios-client/` — Flutter iPhone app (Noir Graphite): dialer, recents, messages, contacts, settings.
- `relay/` — optional internet relay server for away-from-home use (Node).
- `relay-cloudflare/` — same relay on Cloudflare Workers (free, always-on, TLS included).

## Install
1. S8: install `sim-relay-gateway.apk`, open it, grant ALL permissions (SMS, phone, contacts,
   call log, microphone), tap battery exemption, disable Samsung battery optimisation for the app.
   Note the pairing code + local IP shown. Keep S8 charged, SIM in, Wi-Fi/data on.
   **Tap "Set as default phone app" and accept** — Android only lets the default
   phone app (via InCallService) answer/reject/end calls and send real DTMF;
   without it, end-call is refused silently by Android. The gateway screen shows
   call-control status, Answer/End buttons, and a diagnostics log of every call
   command and its result (also mirrored to the iPhone Settings diagnostics log).
   Note: as default phone app, incoming calls show the gateway screen on the S8
   instead of Samsung's call screen.
2. iPhone: add the SideStore source — SideStore → Sources → + → paste
   `https://raw.githubusercontent.com/SaimSuhailQu/sim-relay-source/main/source.json`
   → Add Source → SIM Relay → Install (7-day refresh; updates appear automatically).
   This repo is private, so the source JSON, icon and release IPA are mirrored to the
   public `SaimSuhailQu/sim-relay-source` repo (code stays private). On each new release,
   copy the IPA + APK + updated `sidestore_source.json` there. Manual IPA install also works. Settings → enter pairing
   code + S8 local IP (same Wi-Fi mode) → Save + connect. Allow microphone + notifications.
3. Internet mode: deploy `relay-cloudflare/` to Cloudflare Workers free plan
   (see relay-cloudflare/README.md; Node version in `relay/` also works). Enter the same
   URL in both apps — format `wss://sim-relay.<your-subdomain>.workers.dev` (no path;
   apps append `/?room=<pairing code>&role=...` themselves): S8 gateway "Internet relay
   URL" field → Save + restart service; iPhone Settings → Internet relay URL → mode
   Internet → Save + connect. No app update needed, current versions speak this protocol.

## Features
QR/manual pairing with authenticated channel · SMS in/out incl. OTPs, threads, delivery status ·
incoming call alert, answer/reject, outgoing dial, hangup, DTMF, call log, missed calls ·
two-way call audio (16 kHz PCM) · contacts sync/search · same-Wi-Fi and internet relay modes ·
gateway foreground service, boot restart, SIM/network status · iPhone local notifications.

## Floating pill (v1.3.1)
SSmart POS-style floating pill in the iPhone client: capsule, frosted blur, translucent
Noir Graphite over the ASCII waves, always visible above the tab dock (also now a floating
pill dock). Idle it shows connection path (Same Wi-Fi / Internet relay), S8 battery and
latency — tap opens Settings/status. During a call, minimise the call screen with the
chevron and the pill shows caller + live duration — tap it to return to the call screen.
Content reserves clearance above the pill, so it never covers the keypad or call buttons.
The S8 gateway has an equivalent in-app floating status pill (clients online, path, battery,
call status; tap scrolls to status/call section — it never answers/ends, lock intact).

## Honest limits
- Call-audio capture depends on the S8 audio HAL. If silent, switch gateway audio mode to
  Acoustic (speaker+mic) in iPhone Settings and keep the S8 nearby. Device test decides.
- Sideloaded iPhone app cannot use VoIP push: incoming alerts need the app recently opened/alive.
- USSD codes and emergency calls do not relay. DTMF tones are generated on the gateway and may
  not inject into every call.
- Internet relay audio passes through your relay server as ciphertext (v1.4.0) — see Security below.

## Multi-device (v1.1.0)
Pair as many iPhone clients as you like to one gateway (e.g. iPhone XS + iPhone 15 Pro) with the same pairing code — adding a device never unpairs existing ones, in same-Wi-Fi and internet relay modes. Incoming calls ring every connected client; first answer wins and the others show "answered on <device>". SMS/OTPs sync to all clients. Any client can dial out. Call audio goes only to the answering device. Settings on each client and the gateway home screen list devices with names and online status; set each phone's name in client Settings.

## Does the iPhone app need to stay open?
Backgrounded (home screen / other app): incoming calls ring with a repeating time-sensitive notification and SMS alert, as long as Background keepalive (Settings, default ON) is on — it holds the connection with silent audio, restarts itself after interruptions (real call, Siri, alarm), and the app reconnects + replays a still-ringing call if the socket died. It uses some battery. **Force-quit (swipe away in the app switcher) is different: iOS then stops the app completely and nothing sideloaded can receive calls — no VoIP push without a paid Apple developer account. Leave it in the app switcher.** If iOS kills it under memory pressure, alerts resume on reopen. The Android gateway runs as a foreground service and stays up on its own.

## Security + reliability (v1.4.0, protocol v2)
**Update BOTH sides together** — v1.4.0 speaks an encrypted protocol and
refuses plaintext v1.3 clients/gateways with a plain upgrade message
instead of failing silently. After updating, **re-scan the gateway QR**
on each iPhone: the QR now also carries a high-entropy pairing secret.

- End-to-end AES-256-GCM encryption for control, SMS and audio frames.
  Session keys are HKDF-SHA256 derived from the pairing code + QR
  pairing secret, with per-session salts from both sides, separate
  keys per direction, counter nonces and replay rejection. The
  internet relay only forwards ciphertext envelopes. Manual code-only
  pairing still works but is weaker (the relay room name is the code,
  so code-only keys are relay-derivable) — the apps label it
  "code-only" until you scan the QR.
- Pairing rotation on the S8 (PIN-gated): new code + secret, old code
  invalidated immediately, every phone must re-scan. Per-device revoke
  list on the S8 and from a paired iPhone (a lost phone is cut off at
  once). PIN lockout with doubling backoff after wrong tries. Audit
  log (pair/revoke/lock/unlock/answer/end/rotate) on gateway + iPhone.
  Remote S8 call-control lock toggle from the iPhone. Privacy blur in
  the iOS app switcher.
- Reconnect with exponential backoff + jitter on both sides, gateway
  watchdog (relay/local server/listener/wake-lock self-heal), boot +
  app-update restart, health checklist on both apps, diagnostics
  export/share, crash guards, tighter jitter buffers (~160 ms), and
  mid-call reconnect recovery (call continues on the S8, snapshot +
  audio resume on re-auth).
- Not in this batch: certificate pinning and biometric unlock.

## Calling + SMS + smart rules + shop mode (v1.5.0)
Update BOTH sides (gateway APK + iPhone client); protocol stays v2 encrypted,
all new messages ride the encrypted channel.
- Calling: hold/resume (telecom, only when the call allows hold), mute
  (iPhone uplink + gateway telecom/mic), swap waiting/held call when hold
  is allowed (otherwise reject-second stays, with the reason shown),
  speed dial (long-press 2-9), T9 contact search on the keypad, recents
  search, contact initials avatars (+ capped contact photos), call notes
  per recent, optional gateway call recording (toggle default OFF, consent
  note in both apps, WAV mixed both sides on the S8, share from gateway
  screen), low-battery (<20%) + signal-loss alerts, dual-SIM slot display
  + selection for dial/SMS where Android exposes the SIM account.
- SMS: MMS fetch/display best-effort via the MMS provider (Android gives
  the WAP-push only to the default SMS app; if the provider hides it, MMS
  is notify-only and the gateway log says why), scheduled SMS (gateway
  sends, list/cancel), templates/quick replies, conversation export/share,
  spam keyword filter with Spam folder, OTP auto-copy toggle.
- Smart rules (enforced on the gateway, even with iPhones offline):
  auto-reply SMS when busy/in-call or in silent hours (custom text,
  per-number cooldown, never VIP/blocked/short codes), silent-hours
  schedule (ring suppressed except VIP), VIP numbers always ring.
- Shop mode: missed-call customers join a persistent call-back queue on
  the gateway (Recents tab: tap to call, mark done; repeat misses merge).
