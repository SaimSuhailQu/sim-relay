# iPhone 7 gateway — full install guide (jailbreak → pairing)

This is the step-by-step guide for one install session. Do it in order.
You need: an iPhone 7, a computer, a Lightning cable, Wi-Fi (phone and
computer on the same network) and about 1–2 hours.

**No computer?** If Dopamine is already installed on the phone, use
[Fast path — phone only](#fast-path--phone-only-dopamine-already-installed)
and skip sections 2–4.

> **Know this first:** the tweak (`SimRelayHook`) is built and tested by
> CI, but it has **never run on a real iPhone 7**. It calls private iOS
> functions. If it fails, the phone keeps working; you just do not get
> calls until the hook is fixed. Read the last section before you start.

## 0. Before you start

1. Check the iOS version: **Settings → General → About → Software
   Version**. Write it down. It must be **15.x** (15.8.x is the newest
   iPhone 7 version). This guide is for iOS 15 only.
2. Make a backup: iCloud, or Finder/iTunes on the computer.
3. Set a simple passcode you can remove. You will turn it off for
   palera1n (on iOS 15 the passcode must be off while jailbroken).
4. Keep the iPhone at 50 % or more battery, and use a good USB-A to
   Lightning cable (USB-C cables often fail to enter DFU mode).
5. Do **not** update iOS after the jailbreak. A newer iOS can remove
   it.

## 1. Jailbreak the iPhone 7 (rootless)

Pick **one** of the two paths. Both install to `/var/jb` (rootless),
which the gateway needs.

### Path A — Dopamine + TrollStore (no computer after setup)

Dopamine is semi-untethered: after a reboot, open the Dopamine app and
tap **Jailbreak**. No computer needed again.

**A1. Install TrollStore.** The method depends on your iOS version:

| iOS version | Method | Computer needed? |
|---|---|---|
| 15.0 – 15.4.1 | Open `https://ios.cfw.guide/installing-dopamine` in Safari, install the TrollHelper app, open it, tap **Register Persistence Helper** then **Install TrollStore** | No |
| 15.5 – 15.6.1 | Install **TrollInstallerX** (from jailbreaks.app if it is signed, or with PlumeImpactor) and run it | Yes, unless signed |
| 15.7 – 15.8.6 | Install **TrollInstallerX** (A9 and later build) with PlumeImpactor and run it | Yes |
| 15.8.7 – 15.8.8 | Run **TrollRestore** on the computer (turn **Find My** off first; type `Tips` when asked). Then open Tips on the phone and tap **Install TrollStore** | Yes |

After TrollStore is installed, open it, go to **Settings → Install
Persistence Helper**, and pick `Tips`.

Full official steps, if a screen looks different:
`https://ios.cfw.guide/installing-dopamine-trollstore`

**A2. Install Dopamine.** On the phone, open
`https://ellekit.space/dopamine` in Safari, download the `.ipa`, open
TrollStore, tap **+**, pick the `.ipa`, tap **Install**. Open the
Dopamine app and tap **Jailbreak**.

- On iOS 15.8.7 – 15.8.8 the iPhone 7 (2 GB RAM) may ask you to tap
  **Apply Workaround**. Do it, let it respring, then open Dopamine and
  tap **Jailbreak** again.
- If the phone restarts or the app crashes, just try again.

**A3. Sileo packages.** Open **Sileo** → Sources → ElleKit repo → tap
**ElleKit** → Get. Then Search → **PreferenceLoader** → Get. Tap the
Queued bar → Confirm. Tap **Reboot Device** (this is a userspace
reboot; you stay jailbroken). Then install from Sileo: **OpenSSH** and
**Python 3**.

### Path B — palera1n (rootless, needs a computer)

Use this if Dopamine fails, or if you prefer a simpler, well-tested
tool. palera1n is semi-tethered: after every reboot you reconnect the
phone to a computer and run `palera1n -l` again. Until then tweaks are
off, and the phone works as normal iOS.

- **macOS or Linux:** run
  `/bin/sh -c "$(curl -fsSL https://static.palera.in/scripts/install.sh)"`
  then `palera1n -l` (prefix with `sudo` on Linux). On Linux, stop
  `usbmuxd` first as shown in the official guide. Do not use a virtual
  machine, and avoid AMD Ryzen computers if you can.
- **Windows:** you need a bootable USB drive (8 GB or more). Follow
  `https://ios.cfw.guide/using-palen1x`: Ventoy + palen1x ISO, boot the
  computer from the USB, choose **Shell**, run `palera1n -l`.
- Turn the passcode **off** before you start (Settings → Face ID &
  Passcode → Turn Passcode Off) and keep Find My off if it blocks you.

Full official steps: `https://ios.cfw.guide/installing-palera1n`

When the phone boots, open the **palera1n** app on the home screen,
tap **Sileo**, wait. Then install from Sileo: **ElleKit**,
**PreferenceLoader**, **OpenSSH**, **Python 3**.

## Fast path — phone only (Dopamine already installed)

If the phone already has Dopamine, you do not need a computer. Do this
after the phone is jailbroken (section 1 is already done for you):

1. Open **Sileo** and install **ElleKit**, **PreferenceLoader**,
   **Python 3**, **curl** and **NewTerm 3** (a terminal app).
   Tap the Queued bar → **Confirm**. Tap **Reboot Device** (you stay
   jailbroken) or wait for the respring. Open the Dopamine app and tap
   **Jailbreak** again if the apps are gone.
2. Connect the phone to Wi-Fi.
3. Open **NewTerm 3**. Type `su` and press Return. Type the root
   password (`alpine` if you did not change it).
4. Type this one line and press Return:
   ```sh
   curl -fsSL -o /var/jb/tmp/iphone7-install.sh https://raw.githubusercontent.com/SaimSuhailQu/sim-relay/main/iphone7-gateway/scripts/install-phone-only.sh && sh /var/jb/tmp/iphone7-install.sh
   ```
   The script downloads the tweak package and the bridge from GitHub,
   installs both, restarts the phone daemons and starts the bridge.
   Wait until it prints **Done**.
5. Pair on the same phone or on a second phone. First read the config in
   NewTerm:
   ```sh
   cat /var/jb/etc/simrelay/gateway.json
   ```
   Write down `code` and `secret`.
   Then read the QR line:
   ```sh
   grep 'QR payload' /var/jb/tmp/simrelay_bridge.log | tail -n 1
   ```
   Use these values as in section 5.
6. Go to **section 6** to check it works, and **section 7** if something
   fails.

You can also download the `.deb` by hand in Safari from the release
page:
`https://github.com/SaimSuhailQu/sim-relay/releases/tag/iphone7-gateway-v0.5.15`
Then open it in Filza and tap **Install**. The script above is easier
because it also installs the bridge.

## 2. Prepare the jailbroken phone

1. Connect the phone to the same Wi-Fi as the computer. Find its IP:
   **Settings → Wi-Fi → (i) next to your network → IP Address**.
   Write it down (for example `192.168.1.23`).
2. On the computer, test SSH:
   ```sh
   ssh root@<iphone-ip>
   ```
   The default password is `alpine`. Type it, then change it at once:
   ```sh
   passwd
   ```
3. Check the jailbreak tools:
   ```sh
   ls /var/jb/usr/bin/python3
   ls /var/jb/usr/bin/dpkg
   ls /var/jb/tmp
   ```
   If `python3` is missing, install **Python 3** from Sileo again.
4. Optional but useful: copy your SSH key so you do not type the
   password again: `ssh-copy-id root@<iphone-ip>`.

## 3. Get the tweak package (.deb)

Pick one way.

**Way 1 — GitHub Actions (no build tools on your computer).**
1. Open the repo on GitHub → **Actions** tab → **Build iPhone 7
   gateway tweak**.
2. Open the newest green run → **Artifacts** → download
   `simrelay-iphone7gateway-deb`.
3. Unzip it. You get `com.simrelay.iphone7gateway_0.2.0_iphoneos-arm64.deb`.
   Put it in the `iphone7-gateway/` folder on your computer.

If the workflow has not run yet, press **Run workflow** on the branch
`feat/iphone7-gateway` (or `main` after the PR is merged).

**Way 2 — build it yourself with Theos.**
You need Theos and the iOS 15 SDK on macOS or Linux:
```sh
cd iphone7-gateway/SimRelayHook
make clean package FINALPACKAGE=1
# -> packages/com.simrelay.iphone7gateway_0.2.0_iphoneos-arm64.deb
```
On macOS use `gmake` if plain `make` is too old.

## 4. Copy and install on the phone

**Easiest: the deploy script.** From the `iphone7-gateway/` folder on
the computer:
```sh
chmod +x deploy.sh scripts/install-on-phone.sh
./deploy.sh <iphone-ip> path/to/com.simrelay.iphone7gateway_0.2.0_iphoneos-arm64.deb
```
The script copies the bridge, the LaunchDaemon plist and the tweak
package over SSH, then runs the on-phone installer for you. It asks for
the root password (unless you added an SSH key).

**Manual way.** If you want to see every command:
```sh
scp simrelay_bridge.py com.simrelay.bridge.plist scripts/install-on-phone.sh \
    root@<iphone-ip>:/var/jb/tmp/
scp com.simrelay.iphone7gateway_0.2.0_iphoneos-arm64.deb \
    root@<iphone-ip>:/var/jb/tmp/
ssh root@<iphone-ip>
```
On the phone:
```sh
cd /var/jb/tmp
dpkg -i com.simrelay.iphone7gateway_0.2.0_iphoneos-arm64.deb
sh install-on-phone.sh
```

`install-on-phone.sh` installs `/var/jb/usr/local/bin/simrelay_bridge.py`,
the LaunchDaemon `/var/jb/Library/LaunchDaemons/com.simrelay.bridge.plist`,
restarts `callservicesd` and `mediaserverd` so the tweak loads, and
starts the bridge.

## 5. Pair with your iPhone or the web client

1. On the phone, read the pairing config (the bridge creates it on the
   first start):
   ```sh
   cat /var/jb/etc/simrelay/gateway.json
   ```
   You will see `code` and `secret`. Change them now if you want
   (keep the code at exactly 8 characters, secret 32 hex characters),
   then restart the bridge:
   ```sh
   launchctl kickstart -k system/com.simrelay.bridge
   ```
2. Read the QR payload from the log:
   ```sh
   grep 'QR payload' /var/jb/tmp/simrelay_bridge.log | tail -n 1
   ```
   It looks like
   `simrelay://pair?code=ABCD2345&host=192.168.1.23&relay=wss%3A%2F%2F...&s=<secret>`.
3. Pair a handset:
   - **iOS app:** Settings → **Scan to pair** → scan a QR image of that
     line, or type the code + local IP.
   - **Web client:** open the web client → Pairing tab → **paste QR
     payload**.
4. Put the SIM card in the iPhone 7 and wait for the signal bars.

## 6. Check it works

On the phone:
```sh
ls -la /var/jb/tmp/                          # simrelay_ctrl.sock and simrelay_audio.sock should exist
tail -n 30 /var/jb/tmp/simrelay_bridge.log   # "starting", "QR payload", then "Paired <device>"
launchctl print system/com.simrelay.bridge | head -n 20
```
Then make a test call from the paired handset. The iPhone 7 shows the
normal call, and audio goes to the handset. If the sockets are missing,
the tweak did not load (see next section).

## 7. If something is wrong

| Problem | What to do |
|---|---|
| No `simrelay_ctrl.sock` | Tweak not loaded. Check `dpkg -l | grep simrelay`, run `killall -9 callservicesd mediaserverd`, then `tail /var/jb/tmp/simrelay_bridge.log`. Reboot userspace (`launchctl reboot userspace`) and try again. |
| Bridge not running | `launchctl print system/com.simrelay.bridge` for the error, and check `/var/jb/tmp/simrelay_bridge.log` and `simrelay_bridge.out.log`. Run `python3 /var/jb/usr/local/bin/simrelay_bridge.py` by hand to see the error. |
| `ssh` says connection refused | OpenSSH not installed, or the phone is on other Wi-Fi. Install **OpenSSH** in Sileo. |
| Phone rebooted, tweak is gone | Re-jailbreak: open Dopamine → **Jailbreak** (Path A), or run `palera1n -l` again (Path B). The bridge starts again by itself. |
| `dpkg` refuses the package | Check `uname -m` prints `arm64`, and that the file name ends in `iphoneos-arm64.deb`. |
| Handset pairs but no calls | The tweak loaded but the private call API changed on your iOS build. Get `/var/jb/tmp/simrelay_bridge.log` and open an issue with the iOS version. |
| Call audio silent | The audio hook is the most fragile part. Check `simrelay_audio.sock` exists and that the bridge log says the call owner gets audio. |

## Deeper notes

- The bridge and the tweak talk over UNIX sockets in `/var/jb/tmp`.
  Anyone with root on the phone can read them. That is fine for a phone
  you control. Do not share the phone.
- The local WebSocket server listens on port 8765 on all interfaces.
  Use the QR pairing secret (not code-only) so the link is encrypted.
- Only calls and audio work on this gateway. Contacts, SMS and call log
  return empty or "not supported".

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
`com.simrelay.iphone7gateway_0.7.5_iphoneos-arm64.deb` from the
`iphone7-gateway-v0.5.15` release in Safari on the iPhone 7, open with
Filza/Sileo -> Install (ElleKit + Python 3 + `ca-certificates` first),
userspace reboot if asked. Then install `SimRelayGateway-0.5.15.ipa` via
TrollStore, tap **Run Doctor (Find Culprit)** to verify ports `18765`,
`18767`, and `18769`.
