#!/bin/sh
# Install the SIM Relay iPhone 7 gateway with only the phone.
# Needs a jailbroken iPhone 7 (Dopamine, rootless) and no computer.
# Run as root in NewTerm 3:
#   su
#   curl -fsSL -o /var/jb/tmp/iphone7-install.sh \
#     https://raw.githubusercontent.com/SaimSuhailQu/sim-relay/main/iphone7-gateway/scripts/install-phone-only.sh
#   sh /var/jb/tmp/iphone7-install.sh
set -e

JB=/var/jb
REPO=https://raw.githubusercontent.com/SaimSuhailQu/sim-relay/main/iphone7-gateway
REL=https://github.com/SaimSuhailQu/sim-relay/releases/download/iphone7-gateway-v0.5.23
DEB=com.simrelay.iphone7gateway_0.7.13_iphoneos-arm64.deb

if [ "$(id -u)" != "0" ]; then
    echo "ERROR: run this as root. Type 'su' first (default password: alpine)." >&2
    exit 1
fi

if [ ! -d "$JB" ]; then
    echo "ERROR: $JB is missing. Jailbreak with Dopamine in rootless mode first." >&2
    exit 1
fi

if ! command -v curl >/dev/null 2>&1; then
    echo "ERROR: curl is missing. Install 'curl' in Sileo, then run this again." >&2
    exit 1
fi

PY="$JB/usr/bin/python3"
if [ ! -x "$PY" ]; then
    echo "ERROR: $PY is missing. Install 'Python 3' in Sileo first." >&2
    exit 1
fi

DPKG=$(command -v dpkg 2>/dev/null || true)
[ -n "$DPKG" ] || DPKG="$JB/usr/bin/dpkg"

TMP="$JB/tmp/simrelay-install"
mkdir -p "$TMP"

echo "== Downloading tweak package"
curl -fL --retry 3 -o "$TMP/$DEB" "$REL/$DEB"

echo "== Installing tweak package"
touch "$JB/tmp/.simrelay_installing"
trap 'rm -f "$JB/tmp/.simrelay_installing"' EXIT INT TERM
"$DPKG" --configure -a 2>&1 || true
"$DPKG" -i "$TMP/$DEB"
rm -f "$JB/tmp/.simrelay_installing"

echo "== Downloading bridge and LaunchDaemon"
curl -fsSL --retry 3 -o "$TMP/simrelay_bridge.py" "$REPO/bridge/simrelay_bridge.py"
curl -fsSL --retry 3 -o "$TMP/com.simrelay.bridge.plist" "$REPO/bridge/com.simrelay.bridge.plist"

mkdir -p "$JB/usr/local/bin" "$JB/Library/LaunchDaemons" "$JB/etc/simrelay" "$JB/tmp"
chmod 700 "$JB/etc/simrelay" 2>/dev/null || true
install -m 755 "$TMP/simrelay_bridge.py" "$JB/usr/local/bin/simrelay_bridge.py"
install -m 644 "$TMP/com.simrelay.bridge.plist" "$JB/Library/LaunchDaemons/com.simrelay.bridge.plist"
chown root:wheel "$JB/Library/LaunchDaemons/com.simrelay.bridge.plist" "$JB/Library/LaunchDaemons/com.simrelay.helper.plist" 2>/dev/null || chown 0:0 "$JB/Library/LaunchDaemons/com.simrelay.bridge.plist" "$JB/Library/LaunchDaemons/com.simrelay.helper.plist" 2>/dev/null || true
chmod 644 "$JB/Library/LaunchDaemons/com.simrelay.bridge.plist" "$JB/Library/LaunchDaemons/com.simrelay.helper.plist" 2>/dev/null || true

echo "== Checking TLS CA bundle for internet relay"
"$PY" -c "import os,ssl; p=ssl.get_default_verify_paths(); ok=bool((p.cafile and os.path.exists(p.cafile)) or (p.capath and os.path.isdir(p.capath))); print('TLS CA OK' if ok else 'WARN: install ca-certificates in Sileo for wss:// relay', p.cafile, p.capath)" 2>&1 || true

echo "== Reloading tweak daemons"
killall -9 callservicesd mediaserverd 2>/dev/null || true

echo "== Starting helper and bridge"
launchctl bootstrap system "$JB/Library/LaunchDaemons/com.simrelay.helper.plist" 2>/dev/null || true
launchctl bootout system "$JB/Library/LaunchDaemons/com.simrelay.bridge.plist" 2>/dev/null || true
launchctl bootstrap system "$JB/Library/LaunchDaemons/com.simrelay.bridge.plist" || true
launchctl kickstart -k system/com.simrelay.bridge 2>/dev/null || true
sleep 3

echo "== Status"
"$PY" -c "import socket; [print('LEG',n,p,'OK' if socket.socket().connect_ex(('127.0.0.1',p))==0 else 'MISSING') for n,p in [('ctrl',18765),('tel-sb',18767),('audio-diag',18769)]]"
"$PY" -c "import socket,sys; sys.exit(0 if socket.socket().connect_ex(('127.0.0.1',18767))==0 else 1)" || echo "NOTE: Run 'launchctl reboot userspace' (or sbreload) so SpringBoard (18767) and audio feeders load the tweak."
echo "--- log: $JB/tmp/simrelay_bridge.log"
tail -n 15 "$JB/tmp/simrelay_bridge.log" 2>/dev/null || true
echo
echo "Done. Open SIM Relay GW app to see QR/pairing and run Doctor."
