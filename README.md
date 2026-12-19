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
- Internet relay audio passes through your relay server — host it somewhere you trust.
- Local mode is plain ws on your Wi-Fi with pairing-code authentication; internet mode should use wss.

## Multi-device (v1.1.0)
Pair as many iPhone clients as you like to one gateway (e.g. iPhone XS + iPhone 15 Pro) with the same pairing code — adding a device never unpairs existing ones, in same-Wi-Fi and internet relay modes. Incoming calls ring every connected client; first answer wins and the others show "answered on <device>". SMS/OTPs sync to all clients. Any client can dial out. Call audio goes only to the answering device. Settings on each client and the gateway home screen list devices with names and online status; set each phone's name in client Settings.

## Does the iPhone app need to stay open?
Backgrounded (home screen / other app): incoming calls ring with a repeating time-sensitive notification and SMS alert, as long as Background keepalive (Settings, default ON) is on — it holds the connection with silent audio, restarts itself after interruptions (real call, Siri, alarm), and the app reconnects + replays a still-ringing call if the socket died. It uses some battery. **Force-quit (swipe away in the app switcher) is different: iOS then stops the app completely and nothing sideloaded can receive calls — no VoIP push without a paid Apple developer account. Leave it in the app switcher.** If iOS kills it under memory pressure, alerts resume on reopen. The Android gateway runs as a foreground service and stays up on its own.
