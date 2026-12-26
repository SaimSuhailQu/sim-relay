#!/usr/bin/env python3
"""Self-test for simrelay_bridge.py (pure stdlib, no network needed).

1. Protocol v2 crypto vectors — same values as tests/protocol.test.mjs,
   so the Python gateway interoperates with the Kotlin/Dart/web clients.
2. Local loopback — a fake tweak (control + audio UNIX sockets) and a
   WebSocket client complete hello2 -> auth2 -> ping -> dial -> audio.

Run: python3 iphone7-gateway/bridge/test_bridge.py
"""
import importlib.util
import json
import os, pathlib
import socket
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location(
    "bridge", os.path.join(HERE, "simrelay_bridge.py"))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

fails = 0


def ok(name, cond):
    global fails
    print(("PASS " if cond else "FAIL ") + name)
    if not cond:
        fails += 1


# --- 1. crypto vectors ----------------------------------------------------
gw_salt = bytes.fromhex("000102030405060708090a0b0c0d0e0f")
cl_salt = bytes.fromhex("101112131415161718191a1b1c1d1e1f")
keys = m.derive_keys("ABCD2345", "0123456789abcdef0123456789abcdef",
                     gw_salt, cl_salt)
ok("c2g key vector", keys["c2g"].hex() ==
   "ab4fc04c5ed3e3e4d1d1b7b766e550316dc424aaf3e6d05d694763be1ae8b6f6")
ok("g2c key vector", keys["g2c"].hex() ==
   "28305d9705726e991f79a9d1c51cf01317fbab373442a9ce55a18710c7478e35")
nonce = bytes.fromhex("aabbccdd0000000000000001")
ct = m.aes_gcm_encrypt(keys["c2g"], nonce, b"simrelay-v2|c2g|dev-test",
                       b'{"type":"ping","deviceId":"dev-test"}')
ok("AES-GCM vector", m.b64e(ct) ==
   "0Rpo33p9x48F5prM4q3moXndAQfEGcnFWpWjZGCUyg6Pnbwx3YLTDACBuXD+arMd7dvZuv8=")
ok("decrypt round-trip", m.aes_gcm_decrypt(
    keys["c2g"], nonce, b"simrelay-v2|c2g|dev-test", ct) ==
   b'{"type":"ping","deviceId":"dev-test"}')
try:
    bad = bytearray(ct)
    bad[0] ^= 1
    m.aes_gcm_decrypt(keys["c2g"], nonce, b"simrelay-v2|c2g|dev-test", bytes(bad))
    ok("tamper rejected", False)
except ValueError:
    ok("tamper rejected", True)
ok("auth token vector",
   m.sha256_hex("ABCD2345:deadbeefnonce") ==
   "94d0f5571187c0cde4c2d06c8f4d2fc34655c9a03f81b69abad0543cafd813be")
code_only = m.derive_keys("ABCD2345", "", gw_salt, cl_salt)
ok("code-only keys differ", code_only["c2g"] != keys["c2g"])

# --- 2. loopback ----------------------------------------------------------
tmp = tempfile.mkdtemp(prefix="simrelay-test-")
ctrl_path = os.path.join(tmp, "ctrl.sock")
audio_path = os.path.join(tmp, "audio.sock")
ctrl_srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
ctrl_srv.bind(ctrl_path)
ctrl_srv.listen(1)
audio_srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
audio_srv.bind(audio_path)
audio_srv.listen(1)

probe = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
probe.bind(("127.0.0.1", 0))
port = probe.getsockname()[1]
probe.close()

cfg = {"code": "ABCD2345", "secret": "0123456789abcdef0123456789abcdef",
       "relay": "", "localPort": port, "ctrlSock": ctrl_path,
       "audioSock": audio_path}
bridge = m.Bridge(cfg)
for target in (bridge.ctrl_loop, bridge.audio_loop, bridge.local_loop):
    threading.Thread(target=target, daemon=True).start()

ctrl_conn = [None]
audio_conn = [None]


def accept_ctrl():
    c, _ = ctrl_srv.accept()
    ctrl_conn[0] = c


def accept_audio():
    c, _ = audio_srv.accept()
    audio_conn[0] = c


threading.Thread(target=accept_ctrl, daemon=True).start()
threading.Thread(target=accept_audio, daemon=True).start()

time.sleep(0.6)
ws = m.ws_connect("ws://127.0.0.1:%d" % port)
kind, payload = ws.recv()
hello = json.loads(payload)
ok("local hello2 sent", hello.get("type") == "hello2" and len(hello["gwSalt"]) > 0)
client_salt = os.urandom(16)
device_id = "dev-test"
c_keys = m.derive_keys(cfg["code"], cfg["secret"],
                       m.b64d(hello["gwSalt"]), client_salt)

ws.send_text(json.dumps({"type": "auth2_hello", "v": 2, "d": device_id,
                         "deviceName": "Test iPhone", "clientSalt": m.b64e(client_salt)}))
prefix = os.urandom(4)
counter = [0]
last = [-1]


def enc_send(obj):
    n = m.nonce_for(prefix, counter[0])
    counter[0] += 1
    ct = m.aes_gcm_encrypt(c_keys["c2g"], n, m.aad("c2g", device_id),
                           json.dumps(obj, separators=(",", ":")).encode())
    ws.send_text(json.dumps({"type": "enc", "v": 2, "d": device_id,
                             "n": m.b64e(n), "c": m.b64e(ct)}))


def recv_inner(timeout=3.0):
    ws.sock.settimeout(timeout)
    while True:
        kind, payload = ws.recv()
        if kind == "binary":
            return ("binary", payload)
        o = json.loads(payload)
        if o.get("type") == "enc" and o.get("d") == device_id:
            n = m.b64d(o["n"])
            c = int.from_bytes(n[4:], "big")
            if c <= last[0]:
                continue
            last[0] = c
            pt = m.aes_gcm_decrypt(c_keys["g2c"], n, m.aad("g2c", device_id),
                                   m.b64d(o["c"]))
            return ("json", json.loads(pt))


token = m.sha256_hex(cfg["code"] + ":" + hello["nonce"])
enc_send({"type": "auth2", "token": token, "deviceId": device_id,
          "deviceName": "Test iPhone", "proto": 2})
got_auth = False
got_status = False
for _ in range(6):
    k, o = recv_inner()
    if k == "json" and o.get("type") == "auth_ok":
        got_auth = o.get("strongPairing") is True
    if k == "json" and o.get("type") == "status":
        got_status = True
    if got_auth and got_status:
        break
ok("auth_ok + strong pairing", got_auth)
ok("status sent after auth", got_status)

enc_send({"type": "ping", "deviceId": device_id})
got_pong = False
for _ in range(4):
    k, o = recv_inner()
    if k == "json" and o.get("type") == "pong":
        got_pong = True
        break
ok("ping -> pong", got_pong)

# dial goes to the tweak socket
enc_send({"type": "dial", "number": "+923001234567", "deviceId": device_id})
ctrl_conn[0].settimeout(3)
line = ctrl_conn[0].recv(4096).decode().strip()
ok("dial forwarded to tweak", json.loads(line) ==
   {"cmd": "dial", "number": "+923001234567"})

# tweak says active -> clients get call_state active with owner
ctrl_conn[0].sendall(b'{"event":"call_status","status":1,"uuid":"u1","number":"+923001234567","name":""}\n')
saw_active = False
for _ in range(8):
    k, o = recv_inner()
    if k == "json" and o.get("type") == "call_state" and o.get("state") == "active":
        saw_active = o.get("ownerId") == device_id
        break
ok("call_state active with owner", saw_active)

# downlink audio from tweak -> encrypted SR2A to owner
down_frame = bytes(range(256)) * 2 + bytes(range(128))
time.sleep(0.4)  # let the bridge connect to the audio socket
audio_conn[0].sendall(down_frame)
k, raw = None, None
for _ in range(3):
    k, raw = recv_inner()
    if k == "binary":
        break
ok("downlink frame is binary SR2A", k == "binary" and raw[:4] == b"SR2A")
if k == "binary":
    dev, n, c = m.parse_audio(raw)
    pt = m.aes_gcm_decrypt(c_keys["g2c"], n, m.aad("g2c", device_id), c)
    ok("downlink decrypts to 640-byte PCM", dev == device_id and pt == down_frame)

# uplink audio from client -> tweak
up_frame = bytes([7]) * 640
n = m.nonce_for(prefix, counter[0])
counter[0] += 1
ct = m.aes_gcm_encrypt(c_keys["c2g"], n, m.aad("c2g", device_id), up_frame)
wire = b"SR2A" + bytes([len(device_id)]) + device_id.encode() + n + ct
ws.send_binary(wire)
audio_conn[0].settimeout(3)
got = b""
try:
    while len(got) < 640:
        chunk = audio_conn[0].recv(640 - len(got))
        if not chunk:
            break
        got += chunk
except socket.timeout:
    pass
ok("uplink reaches tweak as 640 bytes", got == up_frame)

# unknown/feature commands are graceful empties, never error banners
for cmd, want in [("get_recordings","recordings"),("get_scheduled","scheduled_list"),
                  ("get_shop","shop_queue"),("get_rules","rules")]:
    enc_send({"type": cmd, "deviceId": device_id})
    got = None
    for _ in range(6):
        k, o = recv_inner()
        if k == "json" and o.get("type") in (want, "error"):
            got = o; break
    ok(cmd + " graceful empty", got is not None and got.get("type") == want)
enc_send({"type": "totally_unknown_xyz", "deviceId": device_id})
got = None
for _ in range(6):
    k, o = recv_inner()
    if k == "json" and o.get("type") in ("unsupported", "error"):
        got = o; break
ok("unknown command graceful", got is not None and got.get("type") == "unsupported")

# status 0 during tel-dial settling must NOT end the call (down=0/up=0
# regression); status 0 after live confirmation / hangup must end it.
bridge.call.update(state="dialing", number="+923001234567", ownerId=device_id)
bridge.call_live_confirmed = False
bridge.hangup_pending_until = 0
bridge.dial_started_at = time.time()
bridge.on_tweak_event('{"event":"call_status","status":0,"number":"+923001234567"}')
ok("status0 ignored while dial settling", bridge.call["state"] == "dialing")
bridge.call_live_confirmed = True
bridge.on_tweak_event('{"event":"call_status","status":0,"number":"+923001234567"}')
ok("status0 ends live-confirmed call + clears owner", bridge.call["state"] == "idle" and bridge.call["ownerId"] == "")
bridge.call.update(state="active", number="+923001234567", ownerId=device_id)
bridge.call_live_confirmed = False
bridge.hangup_pending_until = time.time() + 12
bridge.on_tweak_event('{"event":"call_status","status":0,"number":"+923001234567"}')
ok("status0 confirms hangup ended + clears owner", bridge.call["state"] == "idle" and bridge.call["ownerId"] == "" and bridge.hangup_pending_until == 0)

# hear-tone: test_tone command -> precursor + 100 loud 640B frames
bridge.call.update(state="idle", ownerId="", uuid="")
enc_send({"type": "test_tone", "deviceId": device_id})
tone_msgs = 0; tone_frames = 0; tone_peak = 0
import struct as _st
deadline = time.time() + 5
while time.time() < deadline and tone_frames < 100:
    k, o = recv_inner(timeout=5)
    if k == "binary":
        dev, n, c = m.parse_audio(o)
        pt = m.aes_gcm_decrypt(c_keys["g2c"], n, m.aad("g2c", device_id), c)
        tone_frames += 1
        tone_peak = max(tone_peak, max(abs(x) for x in _st.unpack("<%dh" % (len(pt)//2), pt)))
    elif o.get("type") == "test_tone":
        tone_msgs += 1
ok("hear tone precursor + 100 frames", tone_msgs >= 1 and tone_frames == 100)
ok("hear tone loud (peak>=10000)", tone_peak >= 10000)

# send-tone loopback: arm, send 100 frames, get 100 echoed back
enc_send({"type": "test_loopback", "deviceId": device_id})
time.sleep(0.2)
import math as _math
for nn in range(100):
    fr = _st.pack("<%dh" % 320, *[int(16000 * _math.sin(2*_math.pi*880*(nn*320+i)/16000)) for i in range(320)])
    n = m.nonce_for(prefix, counter[0]); counter[0] += 1
    ct = m.aes_gcm_encrypt(c_keys["c2g"], n, m.aad("c2g", device_id), fr)
    ws.send_binary(b"SR2A" + bytes([len(device_id)]) + device_id.encode() + n + ct)
    time.sleep(0.005)
lb_frames = 0; lb_peak = 0
deadline = time.time() + 5
while time.time() < deadline and lb_frames < 100:
    k, o = recv_inner(timeout=5)
    if k == "binary":
        dev, n, c = m.parse_audio(o)
        pt = m.aes_gcm_decrypt(c_keys["g2c"], n, m.aad("g2c", device_id), c)
        lb_frames += 1
        lb_peak = max(lb_peak, max(abs(x) for x in _st.unpack("<%dh" % (len(pt)//2), pt)))
ok("loopback echoes 100 frames", lb_frames == 100)
ok("loopback loud (peak>=10000)", lb_peak >= 10000)

# --- 3. multi-client isolation: non-owner cannot control owner's call ---
sent_ctrl = []
bridge.ctrl.send_json = lambda o: sent_ctrl.append(o) or True
other = m.Session("dev-other", "Other iPhone", "internet", keys, "nonce", True)
other.authed = True
owner_sess = m.Session(device_id, "Owner iPhone", "internet", keys, "nonce", True)
owner_sess.authed = True
bridge.call.update(state="active", number="+923001234567", ownerId=device_id)
for cmd in ({"type": "hangup"}, {"type": "reject"},
            {"type": "dial", "number": "+923009999999"},
            {"type": "dtmf", "digit": "5"}):
    bridge.handle_command(other, cmd)
ok("non-owner hangup/reject/dial/dtmf refused", sent_ctrl == [] and
   bridge.call["ownerId"] == device_id and bridge.call["state"] == "active")
bridge.call.update(state="ringing", ownerId=device_id)
bridge.handle_command(other, {"type": "answer"})
ok("second answer does not steal owner", bridge.call["ownerId"] == device_id
   and sent_ctrl == [])
bridge.call.update(state="active", ownerId=device_id)
bridge.handle_command(owner_sess, {"type": "dtmf", "digit": "5"})
ok("owner dtmf allowed", sent_ctrl == [{"cmd": "dtmf", "digit": "5"}])
# downlink session selection is owner-only, one path
bridge.sessions.clear(); bridge.local_sessions.clear()
bridge.sessions["dev-other"] = other
bridge.sessions[device_id] = owner_sess
sess_sel, path_sel = bridge.audio_session_for(device_id)
ok("downlink routed to owner session only", sess_sel is owner_sess)

# --- 4. dashboard client registry: phones only, deduped, stale pruned ---
bridge.call.update(state="idle", ownerId="", uuid="")
now = time.time()
xs_relay = m.Session("dev-xs", "iPhone XS", "internet", keys, "nonce", True)
xs_relay.authed = True; xs_relay.last_seen = now
xs_local = m.Session("dev-xs", "iPhone XS", "local", keys, "nonce", False)
xs_local.authed = True; xs_local.last_seen = now
stale = m.Session("dev-15", "iPhone 15 Pro", "internet", keys, "nonce", True)
stale.authed = True; stale.last_seen = now - m.CLIENT_STALE_SEC - 5
unauthed = m.Session("dev-x", "Ghost", "internet", keys, "nonce", True)
unauthed.last_seen = now
bridge.sessions = {"dev-xs": xs_relay, "dev-15": stale, "dev-x": unauthed}
bridge.local_sessions = {12345: xs_local}
reg = bridge.client_registry(now)
ok("same phone local+relay counts once", reg["count"] == 1 and
   reg["clients"][0]["name"] == "iPhone XS" and
   sorted(reg["clients"][0]["transports"]) == ["internet", "local"])
ok("stale phone session pruned", "dev-15" not in bridge.sessions)
ok("unauthed session not counted", all(c["deviceId"] != "dev-x" for c in reg["clients"]))
fresh15 = m.Session("dev-15", "iPhone 15 Pro", "internet", keys, "nonce", True)
fresh15.authed = True; fresh15.last_seen = now
bridge.sessions["dev-15"] = fresh15
ok("two fresh phones count two", bridge.client_registry(now)["count"] == 2)

# --- 5. stale owner/session cleanup: call 2 after call 1 ---
sent_ctrl.clear()
bridge.sessions = {device_id: owner_sess}; bridge.local_sessions = {}
# ended state with stale owner must not block next dial
bridge.call.update(state="ended", number="+1", ownerId="dev-other", uuid="old")
bridge.call_live_confirmed = True; bridge.hangup_pending_until = time.time()+9
bridge.handle_command(owner_sess, {"type": "dial", "number": "+923002222222"})
ok("second dial after ended+stale owner proceeds",
   {"cmd": "dial", "number": "+923002222222"} in sent_ctrl and
   bridge.call["state"] == "dialing" and bridge.call["ownerId"] == device_id)
# bridge thinks active, hook status says 0 (call actually over):
# pre-dial status check clears stale active and dial proceeds.
sent_ctrl.clear()
bridge.call.update(state="active", number="+923002222222", ownerId=device_id, uuid="old2")
bridge.call_live_confirmed = True
_orig_ctrl = bridge.ctrl.send_json
def _status_then_idle(o):
    sent_ctrl.append(o)
    if o.get("cmd") == "status":
        bridge.on_tweak_event('{"event":"call_status","status":0,"number":"+923002222222"}')
    return True
bridge.ctrl.send_json = _status_then_idle
bridge.handle_command(owner_sess, {"type": "dial", "number": "+923003333333"})
ok("second dial after stale active cleared by hook status",
   {"cmd": "dial", "number": "+923003333333"} in sent_ctrl and
   bridge.call["ownerId"] == device_id)
# truly live same-owner call: redial refused, no tel over live call
sent_ctrl.clear()
bridge.call.update(state="active", number="+923003333333", ownerId=device_id)
bridge.call_live_confirmed = True
bridge.ctrl.send_json = lambda o: sent_ctrl.append(o) or True
bridge.handle_command(owner_sess, {"type": "dial", "number": "+923004444444"})
ok("redial over live call refused plainly",
   {"cmd": "dial", "number": "+923004444444"} not in sent_ctrl and
   bridge.call["state"] == "active")
bridge.ctrl.send_json = _orig_ctrl
bridge._clear_call("test end")
ok("clear_call idle no owner", bridge.call["state"] == "idle" and bridge.call["ownerId"] == "")

# --- 6. internet relay keepalive/dead-socket detection ---
ok("relay fresh not stale", not m.relay_stale(1000, 1044))
ok("relay dead after 45s silence", m.relay_stale(1000, 1046))
bridge.relay = "wss://example.invalid"
bridge.relay_ws = None
ok("doctor names internet-relay leg", "internet-relay" in bridge.doctor_report())
class _FakeWS:
    last_rx = time.time()
bridge.relay_ws = _FakeWS()
ok("doctor internet-relay OK when fresh",
   "OK   [internet-relay]" in bridge.doctor_report())
bridge.relay_ws.last_rx = time.time() - 100
ok("doctor internet-relay BAD when half-open dead",
   "BAD  [internet-relay]" in bridge.doctor_report())
bridge.relay_ws = None

# --- 7. internet handshake idempotent vs XS hello2 resend race ---
# XS resends hello2 every 1.5s until ack; a resend in flight used to
# mint a new gw_salt and orphan the client's keys (internet never
# authed, local fine). Same device+clientSalt must get the SAME ack,
# and duplicate auth2_hello must keep the session, not error it away.
class _CaptureWS:
    closed = False
    last_rx = time.time()
    def __init__(self): self.sent = []
    def send_text(self, text): self.sent.append(json.loads(text))
cap = _CaptureWS()
bridge.relay_ws = cap
bridge.sessions = {}; bridge.pending_relay = {}
cs = os.urandom(16)
hello_msg = {"type": "hello2", "v": 2, "d": "dev-net",
             "deviceName": "XS", "clientSalt": m.b64e(cs)}
bridge.on_text(cap, json.dumps(hello_msg), True)
bridge.on_text(cap, json.dumps(hello_msg), True)  # resend in flight
acks = [x for x in cap.sent if x.get("type") == "hello2_ack"]
ok("duplicate hello2 same ack salt+nonce",
   len(acks) == 2 and acks[0]["gwSalt"] == acks[1]["gwSalt"]
   and acks[0]["nonce"] == acks[1]["nonce"])
net_keys = m.derive_keys(cfg["code"], cfg["secret"],
                         m.b64d(acks[0]["gwSalt"]), cs)
auth_hello = {"type": "auth2_hello", "v": 2, "d": "dev-net",
              "deviceName": "XS", "clientSalt": m.b64e(cs)}
bridge.on_text(cap, json.dumps(auth_hello), True)
bridge.on_text(cap, json.dumps(hello_msg), True)   # late duplicate hello2
bridge.on_text(cap, json.dumps(auth_hello), True)  # duplicate auth2_hello
errs = [x for x in cap.sent if x.get("type") == "error"]
ok("duplicate auth2_hello no handshake-expired error", not errs)
sess_net = bridge.sessions.get("dev-net")
ok("internet session kept after duplicates", sess_net is not None)
token = m.sha256_hex(cfg["code"] + ":" + acks[0]["nonce"])
inner = json.dumps({"type": "auth2", "token": token,
                    "deviceId": "dev-net", "deviceName": "XS", "proto": 2},
                   separators=(",", ":"))
n = m.nonce_for(b"\x09\x08\x07\x06", 0)
ct = m.aes_gcm_encrypt(net_keys["c2g"], n, m.aad("c2g", "dev-net"),
                       inner.encode())
bridge.on_text(cap, json.dumps({"type": "enc", "v": 2, "d": "dev-net",
                                "n": m.b64e(n), "c": m.b64e(ct)}), True)
ok("internet auth_ok after duplicate hello race",
   sess_net is not None and sess_net.authed)
# genuinely new attempt (different clientSalt) gets a fresh salt
cap.sent.clear()
bridge.on_text(cap, json.dumps(
    {"type": "hello2", "v": 2, "d": "dev-net", "deviceName": "XS",
     "clientSalt": m.b64e(os.urandom(16))}), True)
acks2 = [x for x in cap.sent if x.get("type") == "hello2_ack"]
ok("new attempt fresh gwSalt", len(acks2) == 1
   and acks2[0]["gwSalt"] != acks[0]["gwSalt"])
bridge.relay_ws = None

# --- 8. internet relay still broken 2026-12-26: CA/keepalive/restart ---
ok("normalize https relay", m.normalize_relay_url("https://sim-relay.saimsuhailqu.workers.dev/") == "wss://sim-relay.saimsuhailqu.workers.dev")
ok("normalize bare host relay", m.normalize_relay_url("sim-relay.saimsuhailqu.workers.dev") == "wss://sim-relay.saimsuhailqu.workers.dev")
ok("normalize empty relay default", m.normalize_relay_url("") == m.DEFAULT_RELAY)
ok("normalize strips stored path/query", m.normalize_relay_url("wss://example.com/?room=ABCD2345&role=gateway") == "wss://example.com")
_ca = pathlib.Path(__file__).resolve().parent.parent / "SimRelayHook/layout/usr/local/share/simrelay/cacert.pem"
ok("bundled CA in deb layout", _ca.is_file() and _ca.stat().st_size > 100000 and b"BEGIN CERTIFICATE" in _ca.read_bytes())
cap2 = _CaptureWS(); bridge.relay_ws = cap2; bridge.sessions = {}
bridge.on_text(cap2, '{"type":"sr_pong"}', True)
ok("sr_pong ignored no reply", cap2.sent == [])
bridge.on_text(cap2, json.dumps({"type": "enc", "v": 2, "d": "dev-gone", "n": "AA==", "c": "AA=="}), True)
ok("orphan enc tells client session restarted",
   any(x.get("type") == "error" and "session restarted" in x.get("message", "") for x in cap2.sent))
bridge.relay_ws = None

ws.close()
print("ALL PASS" if fails == 0 else "%d FAILURES" % fails)
sys.stdout.flush(); sys.stderr.flush()
os._exit(0 if fails == 0 else 1)  # daemon threads race stderr at shutdown
