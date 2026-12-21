#!/bin/sh
# Run this on your computer, inside the iphone7-gateway/ folder:
#   ./deploy.sh <iphone-ip> [path/to/com.simrelay.iphone7gateway_*.deb]
# Copies the bridge, LaunchDaemon plist, tweak .deb and the on-phone
# installer to the iPhone 7 over SSH, then runs the installer as root.
set -e

IP="$1"
DEB="$2"
if [ -z "$IP" ]; then
    echo "Usage: ./deploy.sh <iphone-ip> [path/to/com.simrelay.iphone7gateway_*.deb]" >&2
    exit 1
fi

HERE=$(cd "$(dirname "$0")" && pwd)
BRIDGE="$HERE/bridge/simrelay_bridge.py"
PLIST="$HERE/bridge/com.simrelay.bridge.plist"
ONDEV="$HERE/scripts/install-on-phone.sh"

for f in "$BRIDGE" "$PLIST" "$ONDEV"; do
    [ -f "$f" ] || { echo "ERROR: missing $f" >&2; exit 1; }
done

if [ -z "$DEB" ]; then
    DEB=$(ls -t "$HERE"/SimRelayHook/packages/com.simrelay.iphone7gateway_*.deb \
                  "$HERE"/com.simrelay.iphone7gateway_*.deb 2>/dev/null | head -n 1 || true)
fi
if [ -n "$DEB" ] && [ -f "$DEB" ]; then
    echo "Using tweak package: $DEB"
else
    DEB=""
    echo "WARN: no tweak .deb found (build it with Theos or download the Actions artifact)."
    echo "      The bridge will be installed without the tweak."
fi

HOST="${SSH_USER:-root}@$IP"
REMOTE=/var/jb/tmp/simrelay-deploy

echo "== Copying files to $HOST"
ssh "$HOST" "mkdir -p $REMOTE"
scp "$BRIDGE" "$PLIST" "$ONDEV" "$HOST:$REMOTE/"
if [ -n "$DEB" ]; then
    scp "$DEB" "$HOST:$REMOTE/"
fi

echo "== Running installer on the phone"
if [ -n "$DEB" ]; then
    DEB_NAME=$(basename "$DEB")
    ssh "$HOST" "cd $REMOTE && sh install-on-phone.sh '$DEB_NAME'"
else
    ssh "$HOST" "cd $REMOTE && sh install-on-phone.sh"
fi
