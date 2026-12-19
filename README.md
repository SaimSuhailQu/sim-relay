# SIM Relay
Use your SIM number on a non-PTA iPhone through a PTA-approved Android phone (Galaxy S8).
SIM stays in the S8 — lawful relay, no IMEI tricks, iPhone never registers on the network.

## Pieces
- `android-gateway/` — Kotlin app for the S8: holds SIM, relays calls/SMS/contacts/call log, streams call audio.
- `ios-client/` — Flutter iPhone app (Noir Graphite): dialer, recents, messages, contacts, settings.
- `relay/` — optional internet relay server for away-from-home use.

## Install
1. S8: install `sim-relay-gateway.apk`, open it, grant ALL permissions (SMS, phone, contacts,
   call log, microphone), tap battery exemption, disable Samsung battery optimisation for the app.
   Note the pairing code + local IP shown. Keep S8 charged, SIM in, Wi-Fi/data on.
2. iPhone: add the SideStore source — SideStore → Sources → + → paste
   `https://raw.githubusercontent.com/SaimSuhailQu/sim-relay-source/main/source.json`
   → Add Source → SIM Relay → Install (7-day refresh; updates appear automatically).
   This repo is private, so the source JSON, icon and release IPA are mirrored to the
   public `SaimSuhailQu/sim-relay-source` repo (code stays private). On each new release,
   copy the IPA + updated `sidestore_source.json` there. Manual IPA install also works. Settings → enter pairing
   code + S8 local IP (same Wi-Fi mode) → Save + connect. Allow microphone + notifications.
3. Internet mode: deploy `relay/` (see relay/README.md), enter the same `wss://` URL in both apps,
   iPhone Settings → Internet relay.

## Features
QR/manual pairing with authenticated channel · SMS in/out incl. OTPs, threads, delivery status ·
incoming call alert, answer/reject, outgoing dial, hangup, DTMF, call log, missed calls ·
two-way call audio (16 kHz PCM) · contacts sync/search · same-Wi-Fi and internet relay modes ·
gateway foreground service, boot restart, SIM/network status · iPhone local notifications.

## Honest limits
- Call-audio capture depends on the S8 audio HAL. If silent, switch gateway audio mode to
  Acoustic (speaker+mic) in iPhone Settings and keep the S8 nearby. Device test decides.
- Sideloaded iPhone app cannot use VoIP push: incoming alerts need the app recently opened/alive.
- USSD codes and emergency calls do not relay. DTMF tones are generated on the gateway and may
  not inject into every call.
- Internet relay audio passes through your relay server — host it somewhere you trust.
- Local mode is plain ws on your Wi-Fi with pairing-code authentication; internet mode should use wss.
