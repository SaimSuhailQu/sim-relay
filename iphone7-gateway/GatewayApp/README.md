# SIM Relay iPhone 7 Gateway app (TrollStore IPA)

Single-file Objective-C/UIKit control app (`main.m`) for the jailbroken
iPhone 7 gateway. Built by `.github/workflows/iphone7-gateway-app.yml` into
`SimRelayGateway-0.1.0.ipa` (artifact `simrelay-iphone7-gateway-app-ipa`,
release tag `iphone7-gateway-app-v0.1.0` on pushes to `main`).

> **Status: CI-built, not device-proven.** No claim is made that root spawn,
> install, or dial works on a real iPhone 7 until it is tried there.

## What it does

- **Status** — `/var/jb` presence, Python 3 (`/var/jb/usr/bin/python3`),
  tweak package state from `/var/jb/var/lib/dpkg/status` (root
  `dpkg-query` fallback), control/audio socket existence, bridge daemon via
  `launchctl print system/com.simrelay.bridge`, bridge log freshness,
  `gateway.json` config, and the bundled gateway files.
- **Install / Repair Gateway** — copies the bundled files
  (`gateway/com.simrelay.iphone7gateway.deb`, `gateway/simrelay_bridge.py`,
  `gateway/com.simrelay.bridge.plist`, `gateway/install-on-phone.sh`,
  copied into the `.app` by CI; the `.deb` is built by Theos in the same
  workflow) to `/var/jb/tmp/simrelay-app/`, then runs the installer as root.
  The installer dpkg-installs the tweak, installs the bridge + LaunchDaemon,
  restarts `callservicesd`/`mediaserverd`, and starts the bridge.
  Python 3 and ElleKit must already be installed from Sileo.
- **Start / Stop / Restart Bridge** — `launchctl bootstrap` / `bootout` /
  `kickstart -k` on `system/com.simrelay.bridge`, with `launchctl print`
  and log tail shown as proof.
- **Pairing** — code, en0 Wi-Fi host IP and relay from
  `/var/jb/etc/simrelay/gateway.json` (read as root when mode 600 blocks a
  direct read), plus copyable pairing payload text (no QR picture)
  `simrelay://pair?code=…&host=…&relay=…&s=…` payload the bridge logs.
- **Socket Ping / Dial Test** — connect to `/var/jb/tmp/simrelay_ctrl.sock`,
  send `{"cmd":"ping"}` / `{"cmd":"dial","number":…}`, and report which leg
  failed (no socket / no ack / `dial_ack ok=false` detail / `call_status`).
  Both briefly displace the bridge's control connection; the bridge
  reconnects on its own. Do not test during a live call.
- **Copy Diagnostics** — status + last action + bridge log tail, with the
  pairing secret redacted.

## Root execution

Root work uses `posix_spawn` with a persona override (persona 99,
`POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE`, uid/gid 0), declared manually in
`main.m`, with a plain-spawn fallback if the persona spawn itself fails.
Every root shell first proves `id -u` is 0 and exits 97 otherwise, so a
denied root never half-runs an install as mobile — the app shows the
`[root-check uid=…]` line and the honest error. This needs the TrollStore
entitlements in `entitlements.plist` (`platform-application`,
`no-sandbox`, `no-container`, `persona-mgmt`, …), applied in CI with
`ldid -Sentitlements.plist`. A normally-signed install will not get root.

## Install on the phone

1. Jailbreak rootless with Dopamine; in Sileo install ElleKit and Python 3.
2. Download `SimRelayGateway-0.1.0.ipa` from the GitHub release
   `iphone7-gateway-app-v0.1.0` (or the Actions artifact).
3. Open it in TrollStore → Install. Open **SIM Relay GW**.
4. Tap **Install / Repair Gateway**, then check STATUS + pairing QR.
5. Pair the handset app / web client with the QR, then **Socket Ping**,
   then **Dial Test** to your own number.

## v0.2.0 app / v0.4.0 tweak (2026-12-22 device fix)

Device screenshot proved: persona-spawn root denied (uid 501), tweak
sockets missing, pairing config unreadable (root mode 600). Fixes:
root helper LaunchDaemon in the .deb (`simrelay-helper`, socket
`/var/jb/tmp/simrelay_helper.sock`, peer uid 0/501 only) does
install/repair/start/stop/logs/config for the app; tweak filter now uses
`Executables = (callservicesd, mediaserverd)` (daemons do not match
bundle-ID filters reliably); each hook constructor runs only in its own
daemon and logs injection/bind results to `/var/jb/tmp/simrelay_hook.log`.

**One-time, no laptop:** download
`com.simrelay.iphone7gateway_0.4.0_iphoneos-arm64.deb` from the
`iphone7-gateway-v0.4.0` release in Safari on the iPhone 7, open with
Filza/Sileo -> Install (ElleKit + Python 3 first), userspace reboot if
asked. Then install `SimRelayGateway-0.2.0.ipa` via TrollStore, Refresh
(helper row alive), Install/Repair, Socket Ping, Dial Test.
