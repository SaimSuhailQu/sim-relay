#!/bin/sh
# Run this ON the jailbroken iPhone 7 as root:
#   sh install-on-phone.sh [path/to/com.simrelay.iphone7gateway_*.deb]
# It expects simrelay_bridge.py and com.simrelay.bridge.plist next to it.

JB=/var/jb
DIR=$(cd "$(dirname "$0")" && pwd)

if [ ! -d "$JB" ]; then
    echo "ERROR: $JB is missing. Jailbreak the phone in rootless mode first." >&2
    exit 1
fi

PY="$JB/usr/bin/python3"
if [ ! -x "$PY" ]; then
    echo "ERROR: $PY is missing. Install 'Python 3' in Sileo first." >&2
    exit 1
fi

if [ ! -f "$DIR/simrelay_bridge.py" ] || [ ! -f "$DIR/com.simrelay.bridge.plist" ]; then
    echo "ERROR: simrelay_bridge.py / com.simrelay.bridge.plist not found next to this script." >&2
    exit 1
fi

DPKG=$(command -v dpkg 2>/dev/null || true)
[ -n "$DPKG" ] || DPKG="$JB/usr/bin/dpkg"

DEB="$1"
if [ -z "$DEB" ]; then
    DEB=$(ls "$DIR"/com.simrelay.iphone7gateway_*.deb 2>/dev/null | head -n 1 || true)
fi
if [ -n "$DEB" ] && [ -f "$DEB" ]; then
    echo "== Installing tweak package: $DEB"
    # Prevent postinst from scheduling a competing deferred killall during our run.
    mkdir -p "$JB/tmp"
    touch "$JB/tmp/.simrelay_installing"
    trap 'rm -f "$JB/tmp/.simrelay_installing"' EXIT INT TERM
    # Recover a previous half-configured state (old repair killed helper
    # mid-dpkg) before installing, else Sileo keeps showing corrupt.
    "$DPKG" --configure -a 2>&1; echo "[dpkg --configure -a exit $?]"
    "$DPKG" -i "$DEB"; echo "[dpkg -i exit $?]"
    "$DPKG" --configure com.simrelay.iphone7gateway 2>&1; echo "[dpkg --configure exit $?]"
    "$DPKG" --configure -a 2>&1; echo "[dpkg --configure -a exit $?]"
    rm -f "$JB/tmp/.simrelay_installing"
    echo "--- postinst log (plain error if half-configured):"
    tail -n 20 /var/jb/tmp/simrelay_postinst.log 2>/dev/null || echo "(no postinst log - postinst never ran)"
    "$DPKG" -s com.simrelay.iphone7gateway 2>/dev/null | grep -E '^(Package|Version|Status):' || true
    WANT=$("$JB/usr/bin/dpkg-deb" -f "$DEB" Version 2>/dev/null || echo "")
    GOT=$("$DPKG" -s com.simrelay.iphone7gateway 2>/dev/null | sed -n 's/^Version: //p')
    echo "dpkg version check: want=$WANT got=$GOT"
    if [ -n "$WANT" ] && [ "$WANT" != "$GOT" ]; then echo "ERROR: tweak did not upgrade (want $WANT got $GOT)"; exit 3; fi
else
    echo "WARN: no tweak .deb found. The bridge will be installed, but the tweak must be installed separately."
fi

echo "== Installing bridge and LaunchDaemon"
mkdir -p "$JB/usr/local/bin" "$JB/Library/LaunchDaemons" "$JB/etc/simrelay" "$JB/tmp"
chmod 700 "$JB/etc/simrelay" 2>/dev/null || true
install -m 755 "$DIR/simrelay_bridge.py" "$JB/usr/local/bin/simrelay_bridge.py"
install -m 644 "$DIR/com.simrelay.bridge.plist" "$JB/Library/LaunchDaemons/com.simrelay.bridge.plist"
chown root:wheel "$JB/Library/LaunchDaemons/com.simrelay.bridge.plist" "$JB/Library/LaunchDaemons/com.simrelay.helper.plist" 2>/dev/null || chown 0:0 "$JB/Library/LaunchDaemons/com.simrelay.bridge.plist" "$JB/Library/LaunchDaemons/com.simrelay.helper.plist" 2>/dev/null || true
chmod 644 "$JB/Library/LaunchDaemons/com.simrelay.bridge.plist" "$JB/Library/LaunchDaemons/com.simrelay.helper.plist" 2>/dev/null || true

echo "== Checking TLS CA bundle for internet relay"
"$PY" -c "import os,ssl; p=ssl.get_default_verify_paths(); ok=bool((p.cafile and os.path.exists(p.cafile)) or (p.capath and os.path.isdir(p.capath))); print('TLS CA OK (bundled)' if os.path.exists('/var/jb/usr/local/share/simrelay/cacert.pem') else ('TLS CA OK' if ok else 'WARN: no CA bundle - update deb (bundled CA) for wss:// relay'))" 2>&1 || true

echo "== Helper daemon: bootstrap only here; restart deferred to END of installer (kickstarting helper mid-install killed dpkg -> half-configured/corrupt in Sileo)"
launchctl bootstrap system /var/jb/Library/LaunchDaemons/com.simrelay.helper.plist 2>/dev/null || true

echo "== Reloading tweak daemons"
killall callservicesd mediaserverd 2>/dev/null || true

echo "== Pairing secret kept across installs (create only if missing)"
"$PY" - <<'PYEOF' 2>&1 || true
import json,secrets,os,shutil; p='/var/jb/etc/simrelay/gateway.json'; bak=p+'.bak'; c={};
try:
 c=json.load(open(p)) if os.path.exists(p) else {}
except Exception:
 c={}
if not c.get('secret') and os.path.exists(bak):
 try:
  b=json.load(open(bak)); c=dict(b) if b.get('secret') else c
 except Exception: pass
made=not c.get('secret'); c['secret']=c.get('secret') or secrets.token_hex(16)
if c.get('code'): c['code']=str(c['code']).strip().upper()
if os.path.exists(p): shutil.copyfile(p,bak)
json.dump(c,open(p+'.tmp','w'),indent=2); os.replace(p+'.tmp',p); os.chmod(p,0o600); shutil.copyfile(p,bak); os.chmod(bak,0o600)
print('pairing secret created' if made else 'pairing secret kept - XS stays paired')
PYEOF
echo "== Starting bridge"
launchctl bootout system "$JB/Library/LaunchDaemons/com.simrelay.bridge.plist" 2>/dev/null || true
launchctl bootstrap system "$JB/Library/LaunchDaemons/com.simrelay.bridge.plist" || true
launchctl kickstart -k system/com.simrelay.bridge 2>/dev/null || true
sleep 3
# Probe read-only audio-diag port 18769 — NEVER 18766 (kicks live bridge)!
for i in $(seq 1 30); do "$PY" -c "import socket,sys; sys.exit(0 if all(socket.socket().connect_ex(('127.0.0.1',p))==0 for p in (18765,18769)) else 1)" && break; sleep 1; done
"$PY" -c "import socket; [print('LEG',n,p,'OK' if socket.socket().connect_ex(('127.0.0.1',p))==0 else 'MISSING') for n,p in [('ctrl',18765),('tel-sb',18767),('audio-diag',18769)]]"
"$PY" -c "import socket,sys; sys.exit(0 if socket.socket().connect_ex(('127.0.0.1',18767))==0 else 1)" || echo "ACTION NEEDED: SpringBoard port 18767 is not loaded yet — tap Respring or Userspace Reboot in SIM Relay GW (required for tel: dialing + feeder audio hooks)."
ls -la /tmp/simrelay_* 2>/dev/null || true

echo "== Status"
ls -la "$JB/tmp"/simrelay_* 2>/dev/null || echo "(no simrelay files in $JB/tmp yet)"
echo "--- config: $JB/etc/simrelay/gateway.json (secret not printed)"
[ -f "$JB/etc/simrelay/gateway.json" ] && echo "(config exists - see QR/payload in app)" || echo "(config not created yet)"
echo "--- log: $JB/tmp/simrelay_bridge.log"
tail -n 15 "$JB/tmp/simrelay_bridge.log" 2>/dev/null || true
echo "--- hook log"
tail -n 20 "$JB/tmp/simrelay_hook.log" 2>/dev/null || true
# Now that dpkg+installer are finished, restart helper so new helper code
# loads. Deferred 3s so this script's reply reaches the app first.
nohup sh -c 'sleep 3; launchctl bootstrap system /var/jb/Library/LaunchDaemons/com.simrelay.helper.plist 2>/dev/null; launchctl kickstart -k system/com.simrelay.helper 2>/dev/null' >/dev/null 2>&1 &
echo
echo "Done. Pair with the QR / Copy Pairing Payload in the gateway app."
