# iPhone 7 gateway (rootless)

Use a jailbroken iPhone 7 (iOS 15.8.x, palera1n rootless or Dopamine) as
the SIM-holding gateway instead of the Galaxy S8. It speaks **protocol v2**
(WebSocket relay, AES-256-GCM, HKDF-SHA256 keys), so the existing iOS app
and web client pair with it the same way.

> **Status:** the Python bridge is tested against the protocol v2
> vectors and a local loopback (see `bridge/test_bridge.py`). The Theos
> tweak (`SimRelayHook`) is **untested** — it calls private iOS APIs and
> must be built and tried on your own device. Keep SSH/USB access and
> know how to boot with tweaks disabled before you install it.

## Pieces

| File | Purpose |
|---|---|
| `SimRelayHook/Makefile` | Rootless (`/var/jb`) arm64 Theos build, iOS 15.0+ |
| `SimRelayHook/control` | Debian package metadata (`com.simrelay.iphone7gateway` 0.3.0) |
| `SimRelayHook/SimRelayHook.plist` | Injects only into `callservicesd` and `mediaserverd` |
| `SimRelayHook/RingBuffer.h` | Lock-free SPSC ring buffer of int16 PCM (no locks in the audio callback) |
| `SimRelayHook/ControlHook.xm` | `callservicesd`: silent dial / answer / reject / hangup / DTMF, and call state events on `/var/jb/tmp/simrelay_ctrl.sock` (newline JSON) |
| `SimRelayHook/AudioHook.xm` | `mediaserverd`: hooks `AudioUnitRender`, captures downlink, injects uplink, resamples 8 kHz ↔ 16 kHz, 640-byte (20 ms) frames on `/var/jb/tmp/simrelay_audio.sock` |
| `bridge/simrelay_bridge.py` | Protocol v2 gateway: local WebSocket server on 8765 + internet relay client, encryption, call-status mapping, audio gating. Pure stdlib (own AES-GCM + WebSocket) |
| `bridge/com.simrelay.bridge.plist` | Rootless LaunchDaemon (starts on boot, restarts on exit) |
| `bridge/test_bridge.py` | Crypto vectors + fake-tweak loopback test |
| `INSTALL.md` | Full session guide: jailbreak, Sileo packages, tweak `.deb`, deploy, pair, checks, troubleshooting |
| `deploy.sh` | Copies bridge + plist + `.deb` + installer to the phone over SSH and installs |
| `scripts/install-on-phone.sh` | Runs on the phone as root: dpkg, install bridge/daemon, restart tweak daemons |
| `GatewayApp/` | TrollStore companion app (Noir Graphite): bundles tweak .deb + bridge + plist + installer, one-tap Install/Repair, status, pairing QR, logs, bridge start/stop/restart, socket ping + dial test naming the failing leg |

## Gateway app (no laptop, TrollStore)

Download `SIMRelayGateway.ipa` from the **iphone7-gateway-app-v0.5.6**
GitHub release (built by `.github/workflows/iphone7-gateway-app.yml`),
open it in TrollStore on the jailbroken iPhone 7, then in the app tap
**Install / Repair Gateway**. The app carries the tweak .deb, bridge,
LaunchDaemon plist and installer inside itself and runs the installer
as root (persona spawn; if root is denied it shows the exact output).
Status, pairing QR/code/host/relay, logs, bridge controls, socket ping
and a dial test (reads the tweak `dial_ack`) are in the app.
Prerequisite stays: Dopamine jailbroken + Python 3 from Sileo.
Untested on a real iPhone 7 until device report.

## Install

**Full step-by-step guide (jailbreak → pairing): [`INSTALL.md`](INSTALL.md).**
It covers Dopamine + TrollStore, palera1n, Sileo packages, the prebuilt
`.deb` from GitHub Actions and the pair/check steps.

Short version:

### 1. Prepare the iPhone 7
1. Jailbreak rootless (`/var/jb` active).
2. From Sileo/Zebra install: ElleKit, OpenSSH, Python 3
   (`/var/jb/usr/bin/python3`).
3. Verify `ssh root@<iphone7-ip>` works and `/var/jb/tmp` exists.

### 2. Get the tweak `.deb`
- **No Theos:** download the `simrelay-iphone7gateway-deb` artifact from
  the **Build iPhone 7 gateway tweak** GitHub Actions run (`.github/workflows/iphone7-tweak.yml`).
- **With Theos + iOS 15 SDK:**
```sh
cd iphone7-gateway/SimRelayHook
make clean package
# -> packages/com.simrelay.iphone7gateway_0.3.0_iphoneos-arm64.deb
```

### 3. Copy and install on the iPhone 7
From the `iphone7-gateway/` folder on the computer:
```sh
chmod +x deploy.sh scripts/install-on-phone.sh
./deploy.sh <iphone7-ip> packages/com.simrelay.iphone7gateway_0.3.0_iphoneos-arm64.deb
```
This copies the bridge, plist, on-phone installer and `.deb` over SSH and
runs `scripts/install-on-phone.sh` as root on the phone. Manual steps are
in `INSTALL.md` if you prefer `scp` + `dpkg` by hand.

### 4. Pairing values
On first start the bridge creates `/var/jb/etc/simrelay/gateway.json`
(mode 600) with a random pairing code and 32-hex-char pairing secret:
```json
{
  "code": "ABCD2345",
  "secret": "0123456789abcdef0123456789abcdef",
  "relay": "wss://sim-relay.saimsuhailqu.workers.dev",
  "localPort": 8765
}
```
Edit this file to change the code, secret or relay. Then restart the
bridge (`launchctl kickstart -k system/com.simrelay.bridge`).

The pairing QR payload is written to the log on every start:
```sh
grep 'QR payload' /var/jb/tmp/simrelay_bridge.log
# simrelay://pair?code=ABCD2345&host=<phone-ip>&relay=wss%3A%2F%2F...&s=<secret>
```
Paste that payload into the web client (Pairing tab → paste QR payload)
or make a QR image from it and scan it with the iOS app. Typing the
8-character code only (no `s=`) also works, but is weaker.

### 5. Check
```sh
ls -la /var/jb/tmp/                    # simrelay_ctrl.sock, simrelay_audio.sock
tail -n 20 /var/jb/tmp/simrelay_bridge.log   # "Paired <device> (..., QR-secret)"
```

## How the bridge maps protocol v2

Same handshake as the Android gateway:
- Local (port 8765): gateway sends `hello2` first (gwSalt + nonce).
- Relay: client sends `hello2` (device + clientSalt) → gateway answers
  `hello2_ack` → client sends `auth2_hello` → first encrypted message is
  `auth2` with `token = sha256(code + ":" + nonce)`.
- Keys: HKDF-SHA256 from `code:secret` + gwSalt + clientSalt; a code-only
  fallback is tried once if the strong key fails before auth.
- Control/SMS: `enc` JSON envelopes (`n` nonce, `c` ciphertext+tag), AAD
  `simrelay-v2|<dir>|<deviceId>`, replay counters rejected.
- Audio: `SR2A` binary frames carrying 640-byte PCM16 16 kHz mono. Downlink
  goes only to the call owner; uplink is accepted only from the owner.

Tweak control socket (bridge ↔ `ControlHook.xm`):
- in: `{"cmd":"dial","number":"..."}`, `answer`, `reject`, `hangup`,
  `dtmf`, `status`
- out: `{"event":"call_status","uuid":"...","status":N,"number":"...","name":"..."}`
  with `1` active, `2` holding, `3` dialing, `4` ringing, `6` ended, `7` missed.

## Limits (honest)
- **Calls and audio only.** Contacts, call log, SMS, MMS, hold, call
  waiting, block list, smart rules and gateway lock are Android-gateway
  features. The bridge answers those requests with empty lists or a
  clear "not supported" error.
- **No call-audio routing change.** The audio hook does not mute the
  iPhone 7 earpiece/speaker or switch routes; the call can still be
  audible on the iPhone 7. Turn the iPhone 7 volume down or test with
  the phone away from others.
- **Private API is fragile.** Class/selector names in `callservicesd` and
  the `AudioUnitRender` bus layout in `mediaserverd` vary by iOS build.
  The hook fails softly where it can, but it may need selector fixes on
  your exact iOS version.
- **Same privacy model as Android:** one call owner at a time.
- **Alert sounds on the iPhone 7:** unanswered calls still ring the
  normal phone ringtone on the iPhone 7.
- Only one audio bridge connection (one device) at a time on the audio
  socket; multiple paired handsets share control as on Android.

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
`com.simrelay.iphone7gateway_0.6.6_iphoneos-arm64.deb` from the
`iphone7-gateway-v0.5.6` release in Safari on the iPhone 7, open with
Filza/Sileo -> Install (ElleKit + Python 3 first), userspace reboot if
asked. Then install `SimRelayGateway-0.5.6.ipa` via TrollStore, Refresh
(helper row alive), Install/Repair, Socket Ping, Dial Test.
