#!/usr/bin/env python3
"""SIM Relay iPhone 7 gateway bridge (protocol v2, encrypted).

Runs on a jailbroken iPhone 7 (rootless, /var/jb). It is the gateway side
of the SIM Relay protocol v2, so the existing iOS app and web client pair
with it exactly as they pair with the Android gateway:

  * local WebSocket server on port 8765 (same-Wi-Fi path)
  * WebSocket client to the internet relay (role=gateway)
  * AES-256-GCM envelopes + SR2A audio frames, HKDF-SHA256 keys from
    pairing code + QR pairing secret (code-only fallback supported)
  * UNIX sockets to the SimRelayHook tweak:
      control (newline JSON)  : dial / answer / reject / hangup / dtmf
                                <- call_status events
      audio   (640-byte PCM)  : downlink in, uplink out (16 kHz mono)

Pure Python standard library only (AES-GCM and WebSocket are built in
here) because pip packages are awkward on a rootless jailbreak.
"""
import base64
import hashlib
import hmac
import json
import os
import secrets
import socket
import ssl
import struct
import sys
import threading
import time
import urllib.parse

GW_VERSION = "0.3.28"
CLIENT_STALE_SEC = 45
CLIENT_STATUS_PATH = "/var/jb/tmp/simrelay_clients.json"
DEFAULT_RELAY = "wss://sim-relay.saimsuhailqu.workers.dev"
CONFIG_PATH = "/var/jb/etc/simrelay/gateway.json"
LOG_PATH = "/var/jb/tmp/simrelay_bridge.log"
CTRL_PORT = 18765
AUDIO_PORT = 18766
CTRL_SOCKS = ["/var/jb/tmp/simrelay_ctrl.sock", "/tmp/simrelay_ctrl.sock"]
AUDIO_SOCKS = ["/var/jb/tmp/simrelay_audio.sock", "/tmp/simrelay_audio.sock"]
CTRL_SOCK = CTRL_SOCKS[0]
AUDIO_SOCK = AUDIO_SOCKS[0]
LOCAL_PORT = 8765
FRAME_BYTES = 640  # 320 samples x 16-bit mono @ 16 kHz = 20 ms
CODE_CHARS = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"

_log_lock = threading.Lock()


def log(text):
    line = time.strftime("%Y-%m-%d %H:%M:%S ") + str(text)
    with _log_lock:
        try:
            with open(LOG_PATH, "a", encoding="utf-8") as f:
                f.write(line + "\n")
        except OSError:
            pass
        try:
            sys.stderr.write(line + "\n")
        except Exception:
            pass


# ---------------------------------------------------------------------------
# AES-256-GCM (pure Python, FIPS 197 + NIST SP 800-38D)
# ---------------------------------------------------------------------------

def _gf_mul8(a, b):
    p = 0
    for _ in range(8):
        if b & 1:
            p ^= a
        hi = a & 0x80
        a = (a << 1) & 0xFF
        if hi:
            a ^= 0x1B
        b >>= 1
    return p


def _gf_inv8(a):
    if a == 0:
        return 0
    r, b, e = 1, a, 254
    while e:
        if e & 1:
            r = _gf_mul8(r, b)
        b = _gf_mul8(b, b)
        e >>= 1
    return r


def _rotl8(x, n):
    return ((x << n) | (x >> (8 - n))) & 0xFF


_SBOX = []
for _i in range(256):
    _x = _gf_inv8(_i)
    _SBOX.append(_x ^ _rotl8(_x, 1) ^ _rotl8(_x, 2) ^ _rotl8(_x, 3) ^ _rotl8(_x, 4) ^ 0x63)


def _xtime(a):
    return ((a << 1) ^ 0x1B) & 0xFF if a & 0x80 else (a << 1) & 0xFF


def _expand_key(key):
    nk = len(key) // 4
    nr = nk + 6
    w = [list(key[4 * i:4 * i + 4]) for i in range(nk)]
    rcon = 1
    for i in range(nk, 4 * (nr + 1)):
        t = list(w[i - 1])
        if i % nk == 0:
            t = t[1:] + t[:1]
            t = [_SBOX[b] for b in t]
            t[0] ^= rcon
            rcon = _xtime(rcon)
        elif nk > 6 and i % nk == 4:
            t = [_SBOX[b] for b in t]
        w.append([w[i - nk][j] ^ t[j] for j in range(4)])
    return [bytes(b for word in w[4 * r:4 * r + 4] for b in word) for r in range(nr + 1)]


def _encrypt_block(rk, block):
    s = [block[i] ^ rk[0][i] for i in range(16)]
    last = len(rk) - 1
    for r in range(1, last + 1):
        s = [_SBOX[b] for b in s]
        s[1], s[5], s[9], s[13] = s[5], s[9], s[13], s[1]
        s[2], s[6], s[10], s[14] = s[10], s[14], s[2], s[6]
        s[3], s[7], s[11], s[15] = s[15], s[3], s[7], s[11]
        if r != last:
            for c in range(4):
                i = 4 * c
                a0, a1, a2, a3 = s[i], s[i + 1], s[i + 2], s[i + 3]
                t = a0 ^ a1 ^ a2 ^ a3
                s[i] = a0 ^ t ^ _xtime(a0 ^ a1)
                s[i + 1] = a1 ^ t ^ _xtime(a1 ^ a2)
                s[i + 2] = a2 ^ t ^ _xtime(a2 ^ a3)
                s[i + 3] = a3 ^ t ^ _xtime(a3 ^ a0)
        k = rk[r]
        s = [s[i] ^ k[i] for i in range(16)]
    return bytes(s)


_GCM_R = 0xE1000000000000000000000000000000


def _ghash_mul_table(h):
    # Precompute 16x256 byte lookup tables for GF(2^128) multiply by h.
    # Equivalent to the 128-bit loop, ~8x faster per frame on iPhone 7.
    v = h
    bit_v = [0] * 128
    for i in range(127, -1, -1):
        bit_v[i] = v
        v = ((v >> 1) ^ _GCM_R) if (v & 1) else (v >> 1)
    tbl = []
    for w in range(16):
        bs = bit_v[8 * w:8 * w + 8]
        row = [0] * 256
        for n in range(1, 256):
            lsb = n & -n
            row[n] = row[n ^ lsb] ^ bs[lsb.bit_length() - 1]
        tbl.append(row)
    return tbl


def _ghash_mul(x, y, tbl=None):
    if tbl is not None:
        z = 0
        for w in range(16):
            b = x & 0xFF
            if b:
                z ^= tbl[w][b]
            x >>= 8
            if not x:
                break
        return z
    z = 0
    v = y
    for i in range(127, -1, -1):
        if (x >> i) & 1:
            z ^= v
        if v & 1:
            v = (v >> 1) ^ _GCM_R
        else:
            v >>= 1
    return z


def _ghash(h, data, tbl=None):
    y = 0
    for i in range(0, len(data), 16):
        block = int.from_bytes(data[i:i + 16].ljust(16, b"\0"), "big")
        y = _ghash_mul(y ^ block, h, tbl)
    return y


_AES_CACHE = {}
_AES_CACHE_LOCK = threading.Lock()


def _aes_ctx(key):
    ctx = _AES_CACHE.get(key)
    if ctx is not None:
        return ctx
    with _AES_CACHE_LOCK:
        ctx = _AES_CACHE.get(key)
        if ctx is None:
            rk = _expand_key(key)
            h = int.from_bytes(_encrypt_block(rk, bytes(16)), "big")
            tbl = _ghash_mul_table(h)
            if len(_AES_CACHE) > 32:
                _AES_CACHE.clear()
            ctx = (rk, h, tbl)
            _AES_CACHE[key] = ctx
    return ctx


def _gcm_ctr(rk, j0, data):
    out = bytearray()
    ctr = 2
    for i in range(0, len(data), 16):
        block = _encrypt_block(rk, j0[:12] + struct.pack(">I", ctr))
        chunk = data[i:i + 16]
        out.extend(a ^ b for a, b in zip(chunk, block))
        ctr += 1
    return bytes(out)


def _gcm_tag(rk, h, j0, aad, ct, tbl=None):
    p = (16 - len(aad) % 16) % 16
    q = (16 - len(ct) % 16) % 16
    data = aad + b"\0" * p + ct + b"\0" * q + \
        struct.pack(">QQ", len(aad) * 8, len(ct) * 8)
    s = _ghash(h, data, tbl)
    e = int.from_bytes(_encrypt_block(rk, j0), "big")
    return (s ^ e).to_bytes(16, "big")


def aes_gcm_encrypt(key, nonce, aad, plaintext):
    if len(nonce) != 12:
        raise ValueError("nonce must be 12 bytes")
    rk, h, tbl = _aes_ctx(key)
    j0 = nonce + b"\0\0\0\1"
    ct = _gcm_ctr(rk, j0, plaintext)
    return ct + _gcm_tag(rk, h, j0, aad, ct, tbl)


def aes_gcm_decrypt(key, nonce, aad, blob):
    if len(nonce) != 12 or len(blob) < 16:
        raise ValueError("bad nonce or ciphertext")
    ct, tag = blob[:-16], blob[-16:]
    rk, h, tbl = _aes_ctx(key)
    j0 = nonce + b"\0\0\0\1"
    if not hmac.compare_digest(_gcm_tag(rk, h, j0, aad, ct, tbl), tag):
        raise ValueError("authentication failed")
    return _gcm_ctr(rk, j0, ct)


# ---------------------------------------------------------------------------
# Protocol v2 crypto (mirror of Crypto.kt / protocol.mjs / sim_protocol.dart)
# ---------------------------------------------------------------------------

def hkdf(ikm, salt, info, length=32):
    prk = hmac.new(salt if salt else bytes(32), ikm, hashlib.sha256).digest()
    out = b""
    t = b""
    i = 1
    while len(out) < length:
        t = hmac.new(prk, t + info.encode() + bytes([i]), hashlib.sha256).digest()
        out += t
        i += 1
    return out[:length]


def derive_keys(code, secret, gw_salt, client_salt):
    master = hkdf((code + ":" + secret).encode(), gw_salt + client_salt,
                  "simrelay-v2-master")
    return {
        "c2g": hkdf(master, b"", "simrelay-v2-c2g"),
        "g2c": hkdf(master, b"", "simrelay-v2-g2c"),
    }


def aad(direction, device_id):
    return ("simrelay-v2|" + direction + "|" + device_id).encode()


def b64e(data):
    return base64.b64encode(data).decode()


def b64d(text):
    return base64.b64decode(text)


def counter_of(nonce):
    return int.from_bytes(nonce[4:12], "big")


def nonce_for(prefix, counter):
    return prefix + counter.to_bytes(8, "big")


def sha256_hex(text):
    return hashlib.sha256(text.encode()).hexdigest()


def upgrade_error():
    return ("Gateway is a protocol v2 endpoint (SIM Relay iPhone 7 bridge). "
            "Update the app and pair again.")


# ---------------------------------------------------------------------------
# Minimal WebSocket (RFC 6455) — client and server, text + binary frames
# ---------------------------------------------------------------------------

class WSError(Exception):
    pass


class WS:
    """One WebSocket connection. Reads happen in the owning thread; sends
    are serialised with write_lock."""

    def __init__(self, sock, is_client):
        self.sock = sock
        self.is_client = is_client
        self.buf = bytearray()
        self.write_lock = threading.Lock()
        self.closed = False
        self.last_rx = time.time()

    # -- low level ---------------------------------------------------------
    def _read_into(self, n):
        while len(self.buf) < n:
            chunk = self.sock.recv(max(4096, n - len(self.buf)))
            if not chunk:
                raise WSError("connection closed")
            self.last_rx = time.time()
            self.buf.extend(chunk)
        data = bytes(self.buf[:n])
        del self.buf[:n]
        return data

    def _send_frame(self, opcode, payload):
        if self.closed:
            raise WSError("closed")
        head = bytearray([0x80 | opcode])
        mask = self.is_client
        n = len(payload)
        mbit = 0x80 if mask else 0
        if n < 126:
            head.append(mbit | n)
        elif n < 65536:
            head.append(mbit | 126)
            head.extend(struct.pack(">H", n))
        else:
            head.append(mbit | 127)
            head.extend(struct.pack(">Q", n))
        if mask:
            key = os.urandom(4)
            head.extend(key)
            payload = bytes(b ^ key[i % 4] for i, b in enumerate(payload))
        with self.write_lock:
            self.sock.sendall(bytes(head) + payload)

    def send_text(self, text):
        self._send_frame(0x1, text.encode("utf-8"))

    def send_binary(self, data):
        self._send_frame(0x2, bytes(data))

    def send_ping(self):
        self._send_frame(0x9, b"sr")

    def close(self, code=1000):
        try:
            self._send_frame(0x8, struct.pack(">H", code))
        except Exception:
            pass
        try:
            self.sock.close()
        except Exception:
            pass
        self.closed = True

    # -- receive -----------------------------------------------------------
    def recv(self):
        """Return (kind, payload): kind 'text' or 'binary'. Raises WSError
        on close/EOF."""
        frag_op = None
        frag = bytearray()
        while True:
            b0, b1 = self._read_into(2)
            fin = bool(b0 & 0x80)
            opcode = b0 & 0x0F
            masked = bool(b1 & 0x80)
            length = b1 & 0x7F
            if length == 126:
                length = struct.unpack(">H", self._read_into(2))[0]
            elif length == 127:
                length = struct.unpack(">Q", self._read_into(8))[0]
            if length > 4 * 1024 * 1024:
                raise WSError("frame too large")
            key = self._read_into(4) if masked else None
            payload = self._read_into(length) if length else b""
            if key:
                payload = bytes(b ^ key[i % 4] for i, b in enumerate(payload))
            if opcode == 0x8:
                code = struct.unpack(">H", payload[:2])[0] if len(payload) >= 2 else 1005
                reason = payload[2:].decode("utf-8", "replace") if len(payload) > 2 else ""
                raise WSError("close frame %d %s" % (code, reason))
            if opcode == 0x9:  # ping
                try:
                    self._send_frame(0xA, payload)
                except Exception:
                    pass
                continue
            if opcode == 0xA:  # pong
                continue
            if opcode == 0x0:
                if frag_op is None:
                    continue
                frag.extend(payload)
                if fin:
                    kind = "text" if frag_op == 0x1 else "binary"
                    return kind, bytes(frag)
                continue
            if opcode in (0x1, 0x2):
                if fin:
                    return ("text" if opcode == 0x1 else "binary"), payload
                frag_op = opcode
                frag = bytearray(payload)
                continue
            raise WSError("unknown opcode %d" % opcode)


def _ca_bundle_path():
    """CA bundle for wss:// relay. The jailbroken iPhone 7 python has
    no CA store unless ca-certificates was installed in Sileo, so the
    deb bundles Mozilla roots (layout/usr/local/share/simrelay/).
    Without this the internet relay looped CERTIFICATE_VERIFY_FAILED
    forever while same-Wi-Fi worked (2026-12-26)."""
    cands = [os.environ.get("SIMRELAY_CA", ""),
             "/var/jb/usr/local/share/simrelay/cacert.pem",
             os.path.join(os.path.dirname(os.path.abspath(__file__)),
                          "..", "share", "simrelay", "cacert.pem"),
             "/var/jb/etc/ssl/certs/ca-certificates.crt",
             "/var/jb/usr/local/etc/openssl/cert.pem"]
    for c in cands:
        if c and os.path.isfile(c) and os.path.getsize(c) > 10000:
            return c
    return ""


def ws_connect(url, timeout=15):
    u = urllib.parse.urlparse(url)
    if u.scheme not in ("ws", "wss"):
        raise WSError("bad ws url")
    host = u.hostname
    port = u.port or (443 if u.scheme == "wss" else 80)
    path = u.path or "/"
    if u.query:
        path += "?" + u.query
    sock = socket.create_connection((host, port), timeout=timeout)
    if u.scheme == "wss":
        ca = _ca_bundle_path()
        ctx = (ssl.create_default_context(cafile=ca) if ca
               else ssl.create_default_context())
        sock = ctx.wrap_socket(sock, server_hostname=host)
    sock.settimeout(None)
    key = b64e(os.urandom(16))
    req = ("GET %s HTTP/1.1\r\nHost: %s\r\nUpgrade: websocket\r\n"
           "Connection: Upgrade\r\nSec-WebSocket-Key: %s\r\n"
           "Sec-WebSocket-Version: 13\r\n\r\n" % (path, host, key))
    sock.sendall(req.encode())
    buf = bytearray()
    while b"\r\n\r\n" not in buf:
        chunk = sock.recv(4096)
        if not chunk:
            raise WSError("handshake closed")
        buf.extend(chunk)
        if len(buf) > 65536:
            raise WSError("handshake too big")
    head, rest = bytes(buf).split(b"\r\n\r\n", 1)
    if b" 101 " not in head.split(b"\r\n")[0]:
        raise WSError("handshake rejected: " + head.split(b"\r\n")[0].decode("latin1"))
    expect = base64.b64encode(hashlib.sha1(
        (key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest())
    if expect.lower() not in head.lower():
        raise WSError("bad Sec-WebSocket-Accept")
    ws = WS(sock, is_client=True)
    if rest:
        ws.buf.extend(rest)
    return ws


def ws_accept(conn):
    """Complete the server side of a WebSocket upgrade on conn."""
    buf = bytearray()
    while b"\r\n\r\n" not in buf:
        chunk = conn.recv(4096)
        if not chunk:
            raise WSError("handshake closed")
        buf.extend(chunk)
        if len(buf) > 65536:
            raise WSError("handshake too big")
    head, rest = bytes(buf).split(b"\r\n\r\n", 1)
    lines = head.decode("latin1").split("\r\n")
    headers = {}
    for line in lines[1:]:
        if ":" in line:
            k, v = line.split(":", 1)
            headers[k.strip().lower()] = v.strip()
    key = headers.get("sec-websocket-key", "")
    if not key:
        raise WSError("no websocket key")
    accept = base64.b64encode(hashlib.sha1(
        (key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
    conn.sendall(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n"
                  "Connection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n"
                  % accept).encode())
    ws = WS(conn, is_client=False)
    if rest:
        ws.buf.extend(rest)
    return ws


# ---------------------------------------------------------------------------
# Gateway session (one paired client device)
# ---------------------------------------------------------------------------

class Session:
    def __init__(self, device_id, device_name, transport, keys, nonce,
                 via_relay, ws=None):
        self.device_id = device_id
        self.device_name = device_name or "iPhone"
        self.transport = transport
        self.keys = keys
        self.auth_nonce = nonce
        self.via_relay = via_relay
        self.ws = ws
        self.authed = False
        self.strong = True
        self.fallback = None
        self.send_prefix = secrets.token_bytes(4)
        self.send_counter = 0
        self.last_recv = -1
        self.send_lock = threading.Lock()
        self.recv_lock = threading.Lock()
        self.last_seen = time.time()
        self.created_at = self.last_seen

    def encrypt_text(self, obj):
        text = json.dumps(obj, separators=(",", ":"))
        with self.send_lock:
            nonce = nonce_for(self.send_prefix, self.send_counter)
            self.send_counter += 1
            ct = aes_gcm_encrypt(self.keys["g2c"], nonce,
                                 aad("g2c", self.device_id), text.encode())
        return json.dumps({"type": "enc", "v": 2, "d": self.device_id,
                           "n": b64e(nonce), "c": b64e(ct)})

    def encrypt_audio(self, frame):
        with self.send_lock:
            nonce = nonce_for(self.send_prefix, self.send_counter)
            self.send_counter += 1
            ct = aes_gcm_encrypt(self.keys["g2c"], nonce,
                                 aad("g2c", self.device_id), frame)
        dev = self.device_id.encode()
        return b"SR2A" + bytes([len(dev)]) + dev + nonce + ct

    def decrypt_text(self, nonce_b64, ct_b64):
        try:
            nonce = b64d(nonce_b64)
            if len(nonce) != 12:
                return None
            ctr = counter_of(nonce)
            with self.recv_lock:
                if ctr <= self.last_recv:
                    return None
                pt = aes_gcm_decrypt(self.keys["c2g"], nonce,
                                     aad("c2g", self.device_id), b64d(ct_b64))
                self.last_recv = ctr
                self.last_seen = time.time()
                return pt.decode("utf-8")
        except Exception:
            return None

    def decrypt_audio(self, nonce, ct):
        try:
            if len(nonce) != 12:
                return None
            ctr = counter_of(nonce)
            with self.recv_lock:
                if ctr <= self.last_recv:
                    return None
                pt = aes_gcm_decrypt(self.keys["c2g"], nonce,
                                     aad("c2g", self.device_id), ct)
                self.last_recv = ctr
                self.last_seen = time.time()
                return pt
        except Exception:
            return None


def parse_audio(frame):
    if len(frame) < 5 + 12 + 16 or frame[:4] != b"SR2A":
        return None
    id_len = frame[4]
    if len(frame) < 5 + id_len + 12 + 16:
        return None
    device_id = frame[5:5 + id_len].decode("utf-8", "replace")
    rest = frame[5 + id_len:]
    return device_id, rest[:12], rest[12:]


# ---------------------------------------------------------------------------
# UNIX sockets to the tweak
# ---------------------------------------------------------------------------

class UnixLink:
    """Reconnecting client: localhost TCP primary (daemon sandbox denies
    unix socket files, proven on device), unix socket fallback."""

    def __init__(self, path, name, on_connect=None, port=None):
        self.paths = path if isinstance(path, list) else [path]
        self.path = self.paths[0]
        self.name = name
        self.port = port
        self.sock = None
        self.lock = threading.RLock()
        self.on_connect = on_connect

    def ensure(self):
        with self.lock:
            if self.sock is not None:
                return True
            cands = ([("tcp", self.port)] if self.port else []) + [("unix", p) for p in self.paths]
            for kind, cand in cands:
                try:
                    if kind == "tcp":
                        s = socket.create_connection(("127.0.0.1", cand), timeout=3)
                        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                        s.settimeout(None)
                        label = "127.0.0.1:%d" % cand
                    else:
                        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                        s.connect(cand)
                        label = cand
                    self.path = label
                    self.sock = s
                    if self.on_connect:
                        try:
                            self.on_connect()
                        except Exception:
                            pass
                    log("%s socket connected (%s)" % (self.name, self.path))
                    return True
                except OSError:
                    self.sock = None
                    continue
            return False

    def drop(self, expected_sock=None):
        with self.lock:
            if expected_sock is not None and self.sock is not expected_sock:
                return  # already replaced by a fresh connection
            if self.sock is not None:
                try:
                    self.sock.close()
                except Exception:
                    pass
                self.sock = None

    def _send(self, data):
        # Retry once on a fresh connection: a stale socket (daemon restarted)
        # must not eat the first dial/hangup.
        with self.lock:
            for _ in range(2):
                if self.sock is None and not self.ensure():
                    return False
                try:
                    self.sock.sendall(data)
                    return True
                except OSError:
                    try:
                        self.sock.close()
                    except Exception:
                        pass
                    self.sock = None
            return False

    def send_json(self, obj):
        return self._send((json.dumps(obj, separators=(",", ":")) + "\n").encode())

    def send_raw(self, data):
        return self._send(data)


# ---------------------------------------------------------------------------
# Bridge core
# ---------------------------------------------------------------------------

STATE_FOR_STATUS = {1: "active", 2: "holding", 3: "dialing",
                    4: "ringing", 5: "holding", 6: "ended", 7: "missed"}


def relay_stale(last_rx, now, limit=45):
    """Internet relay socket is dead if nothing (frame or pong)
    arrived within limit seconds despite 15s pings."""
    return (now - last_rx) > limit


def normalize_relay_url(url):
    """Accept wss://, https://, bare host, trailing slash/path junk
    from old configs; always return a clean wss:// base."""
    u = (url or "").strip()
    if not u:
        return DEFAULT_RELAY
    if u.startswith("https://"):
        u = "wss://" + u[len("https://"):]
    elif u.startswith("http://"):
        u = "ws://" + u[len("http://"):]
    elif "://" not in u:
        u = "wss://" + u
    p = urllib.parse.urlparse(u)
    if not p.hostname:
        return DEFAULT_RELAY
    return "%s://%s%s" % (p.scheme, p.hostname,
                           (":%d" % p.port) if p.port else "")


class Bridge:
    def __init__(self, cfg):
        self.cfg = cfg
        self.code = cfg["code"]
        self.secret = cfg.get("secret", "")
        self.relay = normalize_relay_url(cfg.get("relay") or "")
        self.local_port = int(cfg.get("localPort", LOCAL_PORT))
        self.ctrl_path = cfg.get("ctrlSock", CTRL_SOCK)
        self.audio_path = cfg.get("audioSock", AUDIO_SOCK)

        self.sessions = {}          # device_id -> Session (internet relay)
        self.local_sessions = {}    # id(ws) -> Session (local connections)
        self.pending_relay = {}     # device_id -> (gw_salt, nonce)
        self.pending_local = {}     # ws -> (gw_salt, nonce)
        self.pending_seen = {}      # id -> ts (handshake cleanup)
        self._clients_status_sig = None
        self.lock = threading.RLock()
        self.relay_ws = None
        self.relay_lock = threading.Lock()
        self.relay_attempt = 0
        self.relay_connected_at = 0
        self.relay_last_error = ""

        self.call = {"state": "idle", "number": "", "name": "",
                     "ownerId": "", "uuid": ""}
        self._decrypt_fail = {}   # device/key -> last failure log time
        self.audio_started = False
        self.reset_call_counters()
        self.audio_path_name = "none"  # single session audio actually sent on
        self.hangup_pending_until = 0
        self.hangup_generation = 0
        self.dial_started_at = 0
        self.call_live_confirmed = False
        self._owner_missing_since = 0
        self._call_ended_at = 0
        self._call_state_since = 0
        self.device = {"battery": -1, "charging": False, "signalLevel": -1, "carrier": ""}

        self.ctrl = UnixLink([self.ctrl_path]+[x for x in CTRL_SOCKS if x!=self.ctrl_path], "control", port=int(cfg.get("ctrlPort", CTRL_PORT)))
        self.audio = UnixLink([self.audio_path]+[x for x in AUDIO_SOCKS if x!=self.audio_path], "audio", port=int(cfg.get("audioPort", AUDIO_PORT)))

    # -- transport helpers -------------------------------------------------
    def _wire_send(self, sess, text=None, binary=None):
        try:
            if sess.via_relay:
                with self.relay_lock:
                    ws = self.relay_ws
                    if ws is None or ws.closed:
                        return False
                    if text is not None:
                        ws.send_text(text)
                    else:
                        ws.send_binary(binary)
                return True
            ws = sess.ws
            if ws is None or ws.closed:
                return False
            if text is not None:
                ws.send_text(text)
            else:
                ws.send_binary(binary)
            return True
        except Exception as e:
            log("send failed (%s): %s" % (sess.device_name, e))
            return False

    def send_plain(self, text, via_relay, ws=None):
        """Send plaintext handshake/error JSON. Relay is broadcast to all
        clients (same as the Android gateway); local goes to that socket."""
        try:
            if via_relay:
                with self.relay_lock:
                    rws = self.relay_ws
                    if rws is not None and not rws.closed:
                        rws.send_text(text)
            elif ws is not None and not ws.closed:
                ws.send_text(text)
        except Exception:
            pass

    # -- handshake ---------------------------------------------------------
    def on_hello2_relay(self, o):
        dev = (o.get("d") or o.get("deviceId") or "").strip()
        if not dev:
            return
        try:
            client_salt = b64d(o.get("clientSalt") or "")
        except Exception:
            return
        if len(client_salt) != 16:
            return
        # IDEMPOTENT (internet fix 2026-12-26): XS resends hello2 every
        # 1.5s until ack. Minting a NEW gw_salt/nonce per resend broke
        # auth whenever a resend was in flight: client derived keys
        # from ack#1, gateway session used salt#2, decrypt failed
        # ("pairing secret changed"), retry looped the same race.
        # Same device + same clientSalt = same attempt: resend the
        # SAME ack. Different clientSalt = genuinely new attempt.
        with self.lock:
            pending = self.pending_relay.get(dev)
            sess = self.sessions.get(dev)
            if pending is not None and pending[2] == client_salt:
                gw_salt, nonce = pending[0], pending[1]
            elif (sess is not None and sess.via_relay
                  and getattr(sess, "client_salt", None) == client_salt):
                # auth2_hello already consumed the pending entry; a
                # late duplicate hello2 must not orphan that session.
                gw_salt, nonce = sess.gw_salt, sess.auth_nonce
            else:
                gw_salt = os.urandom(16)
                nonce = b64e(os.urandom(16))
                self.pending_relay[dev] = (gw_salt, nonce, client_salt)
            self.pending_seen["relay:"+dev] = time.time()
        ack = {"type": "hello2_ack", "v": 2, "d": dev,
               "gwSalt": b64e(gw_salt), "nonce": nonce, "gwVersion": GW_VERSION}
        self.send_plain(json.dumps(ack, separators=(",", ":")), True)

    def on_auth2_hello(self, o, ws, via_relay):
        dev = (o.get("d") or o.get("deviceId") or "").strip()
        name = o.get("deviceName") or "iPhone"
        if not dev:
            return
        try:
            client_salt = b64d(o.get("clientSalt") or "")
        except Exception:
            return
        if len(client_salt) != 16:
            return
        if via_relay:
            pending = self.pending_relay.pop(dev, None)
            self.pending_seen.pop("relay:"+dev, None)
            if pending is None:
                # Duplicate auth2_hello (duplicate ack on old clients):
                # session for this exact attempt already exists, keep
                # it instead of erroring the handshake away.
                with self.lock:
                    sess = self.sessions.get(dev)
                if (sess is not None and sess.via_relay
                        and getattr(sess, "client_salt", None) == client_salt):
                    return
        else:
            pending = self.pending_local.get(ws)
        if pending is None:
            self.send_plain(json.dumps(
                {"type": "error", "d": dev,
                 "message": "Handshake expired — reconnecting."}), via_relay, ws)
            return
        gw_salt, nonce = pending[0], pending[1]
        strong = derive_keys(self.code, self.secret, gw_salt, client_salt)
        sess = Session(dev, name, "internet" if via_relay else "local",
                       strong, nonce, via_relay, ws=ws)
        sess.client_salt = client_salt
        sess.gw_salt = gw_salt
        sess.fallback = derive_keys(self.code, "", gw_salt, client_salt)
        with self.lock:
            if via_relay:
                self.sessions[dev] = sess
            else:
                self.local_sessions[_ws_key(ws)] = sess

    # -- inbound frames ----------------------------------------------------
    def on_text(self, ws, text, via_relay):
        try:
            o = json.loads(text)
        except Exception:
            return
        t = o.get("type")
        if t in ("sr_pong", "sr_ping"):
            return
        if t == "hello2":
            if via_relay:
                self.on_hello2_relay(o)
            return
        if t == "auth2_hello":
            self.on_auth2_hello(o, ws, via_relay)
            return
        if t == "enc":
            if via_relay:
                self.on_enc(o)
            else:
                self._on_enc_local(ws, o)
            return
        if t in ("auth", "hello", "dial", "answer", "reject", "hangup",
                 "ping", "get_status", "send_sms", "dtmf"):
            dev = o.get("d") or ""
            self.send_plain(json.dumps(
                {"type": "error", "d": dev, "message": upgrade_error()}),
                via_relay, ws)
            return
        log("ignored plaintext message: %r" % (t,))

    def on_enc(self, o):
        dev = o.get("d") or ""
        with self.lock:
            sess = self.sessions.get(dev)
        if sess is None or not sess.via_relay or sess.device_id != dev:
            # Gateway relay socket reconnected and dropped sessions:
            # tell the phone now instead of letting its 16s watchdog
            # discover a dead session (internet looked broken while
            # same-Wi-Fi stayed up).
            if dev:
                now = time.time()
                if now - self._decrypt_fail.get("restart:"+dev, 0) >= 10:
                    self._decrypt_fail["restart:"+dev] = now
                    self.send_plain(json.dumps(
                        {"type": "error", "d": dev,
                         "message": "Gateway session restarted - reconnecting"},
                        separators=(",", ":")), True)
            return
        plain = sess.decrypt_text(o.get("n", ""), o.get("c", ""))
        if plain is None and not sess.authed and sess.fallback is not None:
            fb = sess.fallback
            sess.fallback = None
            retry = Session(dev, sess.device_name, sess.transport, fb,
                            sess.auth_nonce, True, ws=sess.ws)
            retry.strong = False
            with self.lock:
                self.sessions[dev] = retry
            sess = retry
            plain = sess.decrypt_text(o.get("n", ""), o.get("c", ""))
        if plain is None:
            # Usually the phone still has an old pairing secret after a
            # secret change. Log once per 30s and tell an unauthenticated
            # phone plainly instead of dropping every frame silently.
            now = time.time()
            if now - self._decrypt_fail.get(dev, 0) >= 30:
                self._decrypt_fail[dev] = now
                log("encrypted message failed verification from %s - pairing secret mismatch or wrong code (dropped)"
                    % sess.device_name)
                if not sess.authed:
                    self.send_plain(json.dumps({"type": "error", "d": dev,
                        "message": "Pairing failed - the gateway pairing secret changed. On XS open Settings and scan the new QR on the gateway, or paste the new pairing payload."},
                        separators=(",", ":")), True)
            return
        try:
            inner = json.loads(plain)
        except Exception:
            return
        self.on_inner(sess, inner)

    def on_binary(self, ws, data, via_relay):
        parsed = parse_audio(data)
        if not parsed:
            return
        dev, nonce, ct = parsed
        with self.lock:
            sess = self.sessions.get(dev) if via_relay else self.local_sessions.get(_ws_key(ws))
        if sess is None or not sess.authed:
            return
        frame = sess.decrypt_audio(nonce, ct)
        if frame is None:
            return
        # Voice test loopback: echo uplink straight back as downlink.
        if getattr(self, "_loopback_dev", "") == sess.device_id and time.time() < getattr(self, "_loopback_until", 0):
            buf = getattr(self, "_lb_carry", b"") + frame
            while len(buf) >= FRAME_BYTES:
                if self._wire_send(sess, binary=sess.encrypt_audio(buf[:FRAME_BYTES])):
                    self._lb_echoed = getattr(self, "_lb_echoed", 0) + 1
                    if self._lb_echoed == 1:
                        log("test loopback first echo frame -> %s" % sess.device_name)
                buf = buf[FRAME_BYTES:]
            self._lb_carry = buf
            return
        if getattr(self, "_bypass", False):
            return  # kill switch: never inject into a normal call
        # Privacy: uplink only from the call owner.
        owner = self.call.get("ownerId")
        if owner and owner == sess.device_id:
            # Exact framing: never truncate a chunk to its last 640B
            # (chopped mic chunks = periodic buzz). Buffer the PCM stream
            # and forward only whole 20ms frames, carrying remainder.
            buf = getattr(self, "_up_carry", b"") + frame
            while len(buf) >= FRAME_BYTES:
                self.audio_up += 1
                self.last_up_at = time.time()
                self.audio.send_raw(buf[:FRAME_BYTES])
                buf = buf[FRAME_BYTES:]
            self._up_carry = buf
        else:
            if not getattr(self, "_non_owner_logged", False):
                self._non_owner_logged = True
                log("Privacy: uplink frame from non-owner %s dropped (owner=%s)"
                    % (sess.device_name, owner or "none"))

    def on_inner(self, sess, o):
        t = o.get("type")
        if not sess.authed:
            if t != "auth2":
                self._send_sess(sess, {"type": "error",
                                       "message": "Not authenticated — reconnecting."})
                return
            expected = sha256_hex(self.code + ":" + sess.auth_nonce)
            if (o.get("token") or "") != expected:
                log("Pairing FAILED for %s (%s)" % (sess.device_name, sess.transport))
                self._send_sess(sess, {"type": "auth_fail", "message":
                    "Pairing failed — wrong code. Scan the QR on the gateway."})
                return
            sess.authed = True
            sess.last_seen = time.time()
            sess.device_name = (o.get("deviceName") or sess.device_name)
            log("Paired %s (%s, %s)" % (sess.device_name, sess.transport,
                "QR-secret" if sess.strong else "CODE-ONLY"))
            if sess.via_relay:
                with self.lock:
                    self.sessions[sess.device_id] = sess
            self._send_sess(sess, {"type": "auth_ok", "proto": 2,
                                   "strongPairing": sess.strong,
                                   "gwVersion": GW_VERSION})
            self.broadcast_status()
            self.send_call_snapshot(sess)
            return
        self.handle_command(sess, o)

    def _send_sess(self, sess, obj):
        self._wire_send(sess, text=sess.encrypt_text(obj))

    def reset_call_counters(self):
        """Doctor numbers describe THIS call only."""
        self.audio_down = self.audio_up = 0
        self.down_peak = self.down_silent = 0
        self.last_down_at = self.last_up_at = 0
        self.down_recent = []  # (time, peak), last 10s
        self.audio_path_name = "none"
        self._up_carry = b""
        self._no_owner_logged = self._non_owner_logged = False

    def _clear_call(self, reason, broadcast_state=None):
        """Single terminal cleanup: no owner/session/call flag may leak
        into the next call (first call worked, subsequent dials failed
        when ended state/owner/live-confirmed stayed behind)."""
        with self.lock:
            number = self.call.get("number", "")
            prev = self.call.get("state", "idle")
            owner = self.call.get("ownerId", "")
            self.call.update(state="idle", number="", name="",
                             ownerId="", uuid="")
        self.call_live_confirmed = False
        self.hangup_pending_until = 0
        self.dial_started_at = 0
        self.audio_started = False
        self._owner_missing_since = 0
        self._call_ended_at = time.time()
        if prev != "idle" or owner:
            log("call cleanup (%s): %s owner=%s -> idle/no-owner" %
                (reason, prev, owner or "none"))
        if broadcast_state:
            self.broadcast_call_state(broadcast_state, number, "", "")
            self.broadcast_status()
        return number

    def _owner_session_present(self, owner):
        if not owner:
            return False
        with self.lock:
            pool = list(self.sessions.values()) + list(self.local_sessions.values())
        return any(x.authed and x.device_id == owner for x in pool)

    def _cleanup_stale_call(self, reason="stale-check"):
        now = time.time()
        with self.lock:
            state = self.call.get("state", "idle")
            owner = self.call.get("ownerId", "")
        if state in ("idle", "ended", "missed"):
            if owner or state != "idle":
                self._clear_call(reason + " terminal/idle owner")
                return True
            return False
        if state == "dialing" and not self.call_live_confirmed:
            age = now - self.dial_started_at if self.dial_started_at else 999
            if age > 45:
                self._clear_call(reason + " unconfirmed %.0fs" % age,
                                 broadcast_state="ended")
                return True
        if owner and not self._owner_session_present(owner):
            if not self._owner_missing_since:
                self._owner_missing_since = now
            elif now - self._owner_missing_since > 45:
                self._clear_call(reason + " owner session gone >45s",
                                 broadcast_state="ended")
                return True
        else:
            self._owner_missing_since = 0
        return False

    def doctor_report(self):
        """Root-cause Doctor, same shape on iPhone 7 bridge, Android
        gateway and XS: legs OK/BAD, culprits with next step."""
        with self.lock:
            state = self.call.get("state", "idle")
            owner = self.call.get("ownerId", "")
        in_call = state in ("active", "dialing")
        culprits, lines = [], []
        def leg(ok, name, detail, fix=""):
            lines.append("%s [%s] %s" % ("OK  " if ok else "BAD ", name, detail))
            if not ok:
                culprits.append("%s: %s" % (name, fix))
        leg(True, "link", "bridge %s state=%s" % (GW_VERSION, state))
        with self.relay_lock:
            rws = self.relay_ws
        relay_age = (time.time() - rws.last_rx) if rws is not None else -1
        leg(bool(self.relay) and rws is not None and relay_age <= 45,
            "internet-relay",
            "host=%s ca=%s connected=%s lastFrameAge=%s attempt=%d lastError=%s" % (
                urllib.parse.urlparse(self.relay).hostname or "-",
                _ca_bundle_path() or "system/none", rws is not None,
                ("%.0fs" % relay_age) if relay_age >= 0 else "-",
                self.relay_attempt, self.relay_last_error or "-"),
            "internet relay socket dead/half-open or another gateway with the same pairing code replaced it - bridge auto-reconnects (ping every 15s, dead after 45s); check iPhone 7 internet + only one gateway per pairing code")
        leg(not in_call or bool(owner), "owner", "owner=%s state=%s" % (owner or "none", state),
            "call with no owner - downlink sent to nobody; answer/dial from XS")
        leg(not in_call or self.audio_down > 0, "capture-frames",
            "downForwarded=%d" % self.audio_down,
            "no downlink frames from mediaserverd hook - run Doctor in gateway app (unit peaks/gate)")
        now = time.time()
        recent = max((p for t, p in list(getattr(self, "down_recent", [])) if now - t <= 10), default=0)
        up_age = now - getattr(self, "last_up_at", 0) if getattr(self, "last_up_at", 0) else -1
        leg(not in_call or not self.audio_down or now - self.last_down_at <= 3, "downlink-live",
            "lastFrameAge=%.0fs" % ((now - self.last_down_at) if self.last_down_at else -1),
            "downlink stopped mid-call - hook stopped rendering or audio socket dropped")
        leg(not in_call or not self.audio_up or up_age <= 3, "uplink-live",
            "lastMicAge=%.0fs" % up_age, "XS mic stopped arriving mid-call")
        leg(not in_call or recent > 200, "capture-voice",
            "recentPeak=%d callPeak=%d silentFrames=%d/%d lastFrameAge=%ss" % (recent, self.down_peak, self.down_silent, self.audio_down,
                ("%.0f" % (time.time()-self.last_down_at)) if self.last_down_at else "-"),
            "frames forwarded but SILENT - hook selected wrong/silent unit or zeroed inner unit; XS silent + 7 broken; run gateway Doctor for unit peaks")
        leg(not in_call or self.audio_path_name != "none", "audio-path",
            "downlink session: %s (one only, local preferred)" % self.audio_path_name,
            "owner has NO authed session - downlink dropped, XS silent")
        leg(not in_call or not getattr(self, "_bypass", False), "audio-gate",
            "bypass=%s" % getattr(self, "_bypass", False),
            "relay audio bypass ON - tap Relay Audio ON in gateway app")
        leg(not in_call or self.audio_up > 0, "uplink",
            "upReceived=%d" % self.audio_up,
            "XS mic frames not reaching bridge - XS session/owner leg")
        verdict = ("--- NO CULPRIT in bridge legs --- if XS silent, culprit is hook unit selection or XS playback; gateway app Doctor shows unit peaks"
                   if not culprits else
                   "--- CULPRITS FOUND (%d) ---\n%s" % (len(culprits),
                       "\n".join("%d. %s" % (i + 1, c) for i, c in enumerate(culprits))))
        return ("=== DOCTOR VERDICT (iPhone 7 bridge %s) ===\n%s\n%s"
                % (GW_VERSION, "\n".join(lines), verdict))

    # -- commands from clients --------------------------------------------
    def handle_command(self, sess, o):
        t = o.get("type")
        if t in ("answer", "hangup", "reject", "dtmf"):
            self._cleanup_stale_call("pre-" + str(t))
        if t == "ping":
            self._send_sess(sess, {"type": "pong"})
            self.broadcast_status()
        elif t == "get_status":
            self.broadcast_status()
            self.send_call_snapshot(sess)
        elif t == "get_contacts":
            self._send_sess(sess, {"type": "contacts", "items": []})
        elif t == "get_call_log":
            self._send_sess(sess, {"type": "call_log", "items": []})
        elif t == "get_sms":
            self._send_sess(sess, {"type": "sms_list", "items": []})
        elif t == "get_recordings":
            self._send_sess(sess, {"type": "recordings", "items": []})
        elif t == "get_scheduled":
            self._send_sess(sess, {"type": "scheduled_list", "items": []})
        elif t == "get_shop":
            self._send_sess(sess, {"type": "shop_queue", "items": []})
        elif t == "get_rules":
            self._send_sess(sess, {"type": "rules", "rules": {}, "silentNow": False})
        elif t == "get_diagnostics":
            self._send_sess(sess, {"type": "diagnostics", "items": [],
                                   "text": self.doctor_report(),
                                   "gateway": "iPhone 7 bridge " + GW_VERSION})
        elif t == "doctor":
            self._send_sess(sess, {"type": "doctor_report",
                                   "text": self.doctor_report()})
        elif t == "send_sms":
            self._send_sess(sess, {"type": "error", "message":
                "SMS is not supported by the iPhone 7 gateway."})
        elif t == "dial":
            number = (o.get("number") or "").strip()
            if not number:
                return
            self._cleanup_stale_call("pre-dial")
            with self.lock:
                _st, _owner = self.call.get("state"), self.call.get("ownerId")
            if _st in ("dialing", "ringing", "active", "holding"):
                if _owner and _owner != sess.device_id:
                    log("Privacy: dial from non-owner %s refused (owner=%s state=%s)"
                        % (sess.device_name, _owner, _st))
                    self._send_sess(sess, {"type": "call_state",
                                           "state": "answered_elsewhere",
                                           "number": self.call.get("number", ""),
                                           "name": "", "ownerId": _owner})
                    return
                # Same owner redial while bridge still thinks a call is
                # live: ask hook for truth first. Status 0/ended clears
                # stale state and this dial proceeds; a truly live call
                # is refused plainly instead of tel: silently no-oping
                # over the existing call (subsequent-call failure).
                self.ctrl.send_json({"cmd": "status"})
                time.sleep(0.4)
                self._cleanup_stale_call("pre-dial hook-status")
                with self.lock:
                    _st, _owner = self.call.get("state"), self.call.get("ownerId")
                if _st in ("dialing", "ringing", "active", "holding"):
                    log("dial refused: call already %s owner=%s" % (_st, _owner or "none"))
                    self._send_sess(sess, {"type": "error", "message":
                        "A call is already %s on the iPhone 7. End it first, then dial again." % _st})
                    self.broadcast_call_state(_st, self.call.get("number", ""), "", _owner)
                    return
            # New dial cancels any hangup retry from the previous call:
            # a stale retry must never cut this call (device 2026-12-23).
            self.hangup_generation += 1
            self.hangup_pending_until = 0
            self.dial_started_at = time.time()
            self._call_state_since = self.dial_started_at
            self.call_live_confirmed = False
            self.reset_call_counters()
            with self.lock:
                self.call.update(state="dialing", number=number, name="",
                                 ownerId=sess.device_id, uuid="")
            log("dial attempt number=%s owner=%s t0=%.3f" % (number, sess.device_id, self.dial_started_at))
            if self.ctrl.send_json({"cmd": "dial", "number": number}):
                log("dial sent to tweak number=%s" % number)
                self.broadcast_call_state("dialing", number, "", sess.device_id)
            else:
                self._clear_call("dial ctrl send failed")
                self._send_sess(sess, {"type": "error", "message":
                    "iPhone 7 call service is not ready yet. Open SIM Relay GW on the iPhone 7 and tap Repair Helper + Sockets, then dial again."})
                self.broadcast_call_state("ended", number, "", "")
                self.broadcast_status()
        elif t == "answer":
            with self.lock:
                if self.call.get("state") != "ringing":
                    self._send_sess(sess, {"type": "error",
                                           "message": "No incoming call to answer."})
                    return
                _owner = self.call.get("ownerId")
                if _owner and _owner != sess.device_id:
                    self._send_sess(sess, {"type": "call_state",
                                           "state": "answered_elsewhere",
                                           "number": self.call.get("number", ""),
                                           "name": "", "ownerId": _owner})
                    return
                self.call["ownerId"] = sess.device_id
            if not self.ctrl.send_json({"cmd": "answer"}):
                self._send_sess(sess, {"type": "error", "message": "iPhone 7 call service is not ready yet - tap Repair in SIM Relay GW."})
        elif t in ("hangup", "reject"):
            with self.lock:
                _owner = self.call.get("ownerId")
            if _owner and _owner != sess.device_id:
                log("Privacy: %s from non-owner %s refused (owner=%s)"
                    % (t, sess.device_name, _owner))
                self._send_sess(sess, {"type": "error",
                                       "message": "Call is on the other paired phone."})
                return
            # v0.3.10: do not declare ended until hook confirms; keep
            # re-sending hangup while tweak still reports a live call
            # (XS hangup did not cut iPhone 7, device-proven).
            self.hangup_generation += 1
            gen = self.hangup_generation
            self.hangup_pending_until = time.time() + 12
            self.ctrl.send_json({"cmd": t})
            log("%s sent to tweak, awaiting ended confirmation" % t)
            def _retry():
                for delay in (1.5, 3.0, 5.0):
                    time.sleep(delay)
                    if gen != self.hangup_generation or time.time() > self.hangup_pending_until:
                        return
                    log("hangup retry (no ended confirmation yet)")
                    self.ctrl.send_json({"cmd": "hangup"})
                if gen == self.hangup_generation and time.time() <= self.hangup_pending_until:
                    self._clear_call("hangup retry timeout", broadcast_state="ended")
            threading.Thread(target=_retry, daemon=True).start()
        elif t == "dtmf":
            d = (o.get("digit") or "")[:1]
            _owner = self.call.get("ownerId")
            if d and _owner and _owner != sess.device_id:
                log("Privacy: dtmf from non-owner %s refused" % sess.device_name)
                return
            if d:
                self.ctrl.send_json({"cmd": "dtmf", "digit": d})
        elif t == "test_tone":
            log("test tone requested by %s (%s)" % (sess.device_name, sess.transport))
            self.send_test_tone(sess)
        elif t == "test_loopback":
            _owner = self.call.get("ownerId")
            if _owner and _owner != sess.device_id and self.call.get("state") in ("dialing", "ringing", "active", "holding"):
                self._send_sess(sess, {"type": "error",
                                       "message": "Voice test unavailable while the other phone is on a call."})
                return
            self._loopback_until = time.time() + 6
            self._loopback_dev = sess.device_id
            self._lb_carry = b""
            self._lb_echoed = 0
            # Precursor to all sessions of this device so XS opens playback
            # even if its local start raced the first echoed frames.
            with self.lock:
                pool = [x for x in list(self.sessions.values()) + list(self.local_sessions.values()) if x.authed and x.device_id == sess.device_id]
            for x in (pool or [sess]):
                self._send_sess(x, {"type": "test_tone"})
            log("test loopback armed for %s (%s, %d session(s))" % (sess.device_name, sess.transport, len(pool or [sess])))
        elif t == "audio_start":
            self.audio_started = True
            self.audio.ensure()
        elif t == "audio_stop":
            self.audio_started = False
        elif t == "set_audio_mode":
            pass  # iPhone 7 audio routing is fixed by the tweak
        elif t == "test_ring":
            self._send_sess(sess, {"type": "call_state", "state": "ringing",
                                   "number": "+10000000000", "name": "Test ring",
                                   "ownerId": ""})
        elif t in ("block_number", "unblock_number", "set_lock", "revoke_device",
                   "unrevoke_device", "hold_call", "unhold_call",
                   "reject_waiting", "set_mute", "swap_call", "set_recording",
                   "set_sim_slot", "set_rules", "schedule_sms",
                   "cancel_scheduled", "shop_done", "shop_clear_done"):
            # Graceful no-op: feature not on iPhone 7 gateway, never an
            # error banner on XS. Refresh status so UI settles.
            log("unsupported command %s ignored (graceful)" % t)
            self.broadcast_status()
        else:
            log("unknown command %r ignored (graceful)" % (t,))
            self._send_sess(sess, {"type": "unsupported", "cmd": t or "",
                                   "items": []})
            self.broadcast_status()

    # -- broadcast to clients ---------------------------------------------
    def _prune_stale_sessions(self, now=None):
        """Drop phone sessions with no authenticated traffic for
        CLIENT_STALE_SEC (clients ping every 5s). The dashboard used
        to show internal ctrl sockets (bridge + app probe = 2) as
        "clients"; this registry is phones only, deduped by device."""
        now = now or time.time()
        removed = []
        with self.lock:
            owner = self.call.get("ownerId", "")
            live_call = self.call.get("state") in ("dialing", "ringing", "active", "holding")
            for dev, sess in list(self.sessions.items()):
                age = now - getattr(sess, "last_seen", now)
                if age > CLIENT_STALE_SEC and not (live_call and dev == owner):
                    self.sessions.pop(dev, None); removed.append(sess)
            for key, sess in list(self.local_sessions.items()):
                age = now - getattr(sess, "last_seen", now)
                closed = sess.ws is not None and getattr(sess.ws, "closed", False)
                if closed or (age > CLIENT_STALE_SEC and not (live_call and sess.device_id == owner)):
                    self.local_sessions.pop(key, None); removed.append(sess)
            for key, ts in list(self.pending_seen.items()):
                if now - ts > CLIENT_STALE_SEC:
                    self.pending_seen.pop(key, None)
                    if key.startswith("relay:"):
                        self.pending_relay.pop(key[6:], None)
            # pending_local entries are removed by serve_local finally;
            # a wedged handshake socket is closed by stale age below.
            for ws in list(self.pending_local.keys()):
                ts = self.pending_seen.get("local:"+str(_ws_key(ws)))
                if ts is None:
                    self.pending_seen["local:"+str(_ws_key(ws))] = now
        for sess in removed:
            log("stale client session removed: %s (%s, no traffic %.0fs)"
                % (sess.device_name, sess.transport,
                   now - getattr(sess, "last_seen", now)))
            if not sess.via_relay and sess.ws is not None:
                try: sess.ws.close()
                except Exception: pass
        return removed

    def client_registry(self, now=None):
        now = now or time.time()
        self._prune_stale_sessions(now)
        by_dev = {}
        with self.lock:
            pool = list(self.sessions.values()) + list(self.local_sessions.values())
        for sess in pool:
            if not sess.authed:
                continue
            cur = by_dev.get(sess.device_id)
            entry = {"deviceId": sess.device_id, "name": sess.device_name,
                     "transports": [sess.transport],
                     "lastSeenAgoSec": max(0, int(now - sess.last_seen))}
            if cur is None:
                by_dev[sess.device_id] = entry
            else:
                if sess.transport not in cur["transports"]:
                    cur["transports"].append(sess.transport)
                cur["lastSeenAgoSec"] = min(cur["lastSeenAgoSec"], entry["lastSeenAgoSec"])
        clients = sorted(by_dev.values(), key=lambda x: x["name"].lower())
        return {"count": len(clients), "clients": clients, "updatedAt": int(now),
                "staleAfterSec": CLIENT_STALE_SEC}

    def publish_client_status(self, now=None, force=False):
        reg = self.client_registry(now)
        sig = json.dumps([(c["deviceId"], c["name"], tuple(c["transports"]))
                          for c in reg["clients"]], sort_keys=True)
        if not force and sig == self._clients_status_sig:
            return reg
        self._clients_status_sig = sig
        try:
            tmp = CLIENT_STATUS_PATH + ".tmp"
            with open(tmp, "w") as f:
                json.dump(reg, f, separators=(",", ":"))
            os.chmod(tmp, 0o666)
            os.replace(tmp, CLIENT_STATUS_PATH)
        except Exception:
            pass
        return reg

    def all_authed(self):
        self._prune_stale_sessions()
        with self.lock:
            relay = [s for s in self.sessions.values() if s.via_relay and s.authed]
            local = [s for s in self.local_sessions.values() if s.authed]
        return relay + local

    def broadcast_text(self, obj):
        for sess in self.all_authed():
            try:
                self._send_sess(sess, obj)
            except Exception:
                pass

    def broadcast_status(self):
        with self.lock:
            call_state = self.call["state"]
            if call_state in ("dialing", "ringing", "holding"):
                gw_state = call_state
            elif call_state == "active":
                gw_state = "active"
            else:
                gw_state = "idle"
            number = self.call["number"]
        d = self.device
        self.broadcast_text({"type": "status", "sim": "iPhone 7 · SIM",
                             "callState": gw_state, "callNumber": number,
                             "battery": d.get("battery", -1),
                             "charging": bool(d.get("charging")),
                             "signalLevel": d.get("signalLevel", -1),
                             "carrier": d.get("carrier", ""),
                             "audioSent": self.audio_down,
                             "audioRecv": self.audio_up,
                             "relayConnected": self.relay_ws is not None,
                             "relayError": self.relay_last_error or ""})
        self.publish_client_status()

    def broadcast_call_state(self, state, number, name, owner):
        self.broadcast_text({"type": "call_state", "state": state,
                             "number": number or "", "name": name or "",
                             "ownerId": owner or "", "muted": False,
                             "canSwap": False})

    def send_call_snapshot(self, sess):
        self._cleanup_stale_call("snapshot")
        with self.lock:
            st = self.call["state"]
        if st not in ("dialing", "ringing", "active", "holding"):
            return
        try:
            self._send_sess(sess, {"type": "call_state", "state": st,
                                   "number": self.call["number"],
                                   "name": self.call["name"],
                                   "ownerId": self.call["ownerId"],
                                   "muted": False, "canSwap": False})
        except Exception:
            pass

    # -- events from the tweak --------------------------------------------
    def on_tweak_event(self, line):
        try:
            o = json.loads(line)
        except Exception:
            return
        ev = o.get("event")
        if ev == "pong":
            log("tweak pong: %s" % o.get("detail", ""))
            return
        if ev == "dial_ack":
            log("dial_ack ok=%s number=%s detail=%s +%.2fs" % (
                o.get("ok"), o.get("number", ""), o.get("detail", ""),
                time.time() - self.dial_started_at if self.dial_started_at else -1))
            if not o.get("ok"):
                self._clear_call("dial_ack failed")
                self.broadcast_text({"type": "error", "message":
                    "iPhone 7 gateway dial failed: %s" % o.get("detail", "unknown leg")})
                self.broadcast_call_state("ended", o.get("number", ""), "", "")
                self.broadcast_status()
            return
        if ev == "action_ack":
            log("action_ack %s ok=%s detail=%s" % (o.get("action"), o.get("ok"), o.get("detail","")))
            return
        if ev == "dial_verify":
            log("dial_verify status=%s number=%s" % (o.get("status"), o.get("number","")))
            st = STATE_FOR_STATUS.get(o.get("status"))
            if st in ("dialing", "ringing", "active", "holding") and \
                    time.time() >= getattr(self, "hangup_pending_until", 0):
                self.call_live_confirmed = True
                with self.lock:
                    self.call["state"] = st
                    if o.get("number"):
                        self.call["number"] = o.get("number")
                    owner = self.call.get("ownerId", "")
                    number = self.call.get("number", "")
                    name = self.call.get("name", "")
                self.broadcast_call_state(st, number, name, owner)
                self.broadcast_status()
            return
        if ev != "call_status":
            log("tweak event %s" % ev)
            return
        status = o.get("status")
        state = STATE_FOR_STATUS.get(status)
        if status == 0:
            # Status 0 = unknown/no TUCall yet, NOT proof of ended.
            # SpringBoard tel: dial takes ~10s before a call object /
            # audio graph exists; treating 0 as ended killed XS audio
            # ~6s into dialing (down=0 up=0, device 2026-12-23).
            # Only a hangup awaiting confirmation, or a call previously
            # confirmed live by a non-zero status, may end on 0.
            prev_state = self.call.get("state", "idle")
            dial_age = time.time() - self.dial_started_at if self.dial_started_at else 999
            if time.time() < self.hangup_pending_until or self.call_live_confirmed or dial_age > 45:
                state = "ended"
                log("call_status 0 -> ended (hangup_pending=%s live_confirmed=%s prev=%s)" % (
                    time.time() < self.hangup_pending_until, self.call_live_confirmed, prev_state))
            else:
                log("call_status 0 ignored (prev=%s dial_age=%.1fs, tel dial still settling)" % (
                    prev_state, time.time() - self.dial_started_at if self.dial_started_at else -1))
                return
        if state is None:
            return
        if state in ("dialing", "ringing", "active", "holding"):
            self.call_live_confirmed = True
        if state in ("dialing", "active", "holding", "ringing") and \
                time.time() < getattr(self, "hangup_pending_until", 0):
            log("hangup pending: suppressing re-adopt %s, re-sending hangup" % state)
            self.ctrl.send_json({"cmd": "hangup"})
            return
        if state in ("ended", "missed"):
            self.hangup_pending_until = 0
        number = o.get("number") or self.call.get("number") or ""
        name = o.get("name") or ""
        uuid = o.get("uuid") or ""
        with self.lock:
            prev = self.call["state"]
            owner = self.call["ownerId"]
        if prev in ("idle", "ended", "missed") and state in ("dialing", "ringing", "active", "holding"):
            self.reset_call_counters()
            self._owner_missing_since = 0
        log("call_status %s -> %s (%s) +%.2fs" % (prev, state, number,
            time.time() - self.dial_started_at if self.dial_started_at else -1))
        if state in ("ended", "missed"):
            # Broadcast terminal, store idle/no-owner: ended+owner must
            # never poison the next dial.
            self._clear_call("tweak " + state)
            self.broadcast_call_state(state, number, name, "")
            self.broadcast_status()
            return
        if state != prev:
            self._call_state_since = time.time()
        with self.lock:
            self.call.update(state=state, number=number, name=name,
                             ownerId=owner, uuid=uuid)
        self.broadcast_call_state(state, number, name, owner)
        self.broadcast_status()

    def ctrl_loop(self):
        while True:
            if not self.ctrl.ensure():
                time.sleep(1.0)
                continue
            sock = self.ctrl.sock
            buf = b""
            try:
                while True:
                    chunk = sock.recv(4096)
                    if not chunk:
                        raise OSError("eof")
                    buf += chunk
                    while b"\n" in buf:
                        line, buf = buf.split(b"\n", 1)
                        line = line.strip()
                        if line:
                            self.on_tweak_event(line.decode("utf-8", "replace"))
            except Exception:
                self.ctrl.drop(sock)
                time.sleep(0.5)

    def device_loop(self):
        sb_missing_logged = False
        while True:
            try:
                sk = socket.create_connection(("127.0.0.1", 18767), timeout=3)
                sk.sendall(b"status\n")
                data = b""
                while b"\n" not in data:
                    chunk = sk.recv(1024)
                    if not chunk: break
                    data += chunk
                sk.close()
                o = json.loads(data.decode("utf-8", "replace").strip() or "{}")
                if isinstance(o, dict) and o:
                    self.device.update(o)
                if sb_missing_logged:
                    sb_missing_logged = False
                    log("SpringBoard 18767 is now reachable")
            except Exception as e:
                if not sb_missing_logged:
                    sb_missing_logged = True
                    log("SpringBoard 18767 unreachable (%s) - respring/userspace reboot needed for tel: dialing" % e)
            time.sleep(60)

    def send_test_tone(self, sess=None):
        """Easy voice test: 880Hz tone, 2s, exact 640B frames paced 20ms."""
        def _run():
            import math, struct as _st
            with self.lock:
                pool = [x for x in list(self.sessions.values()) + list(self.local_sessions.values()) if x.authed]
            if sess is not None:
                # Same handset may hold local + relay sessions; tone to
                # every live session of that device so the path XS is
                # actually listening on always gets it.
                targets = [x for x in pool if x.device_id == sess.device_id] or [sess]
            else:
                _owner = self.call.get("ownerId")
                targets = ([x for x in pool if x.device_id == _owner]
                           if _owner and self.call.get("state") in ("dialing", "ringing", "active", "holding")
                           else pool)
            for x in targets:
                self._send_sess(x, {"type": "test_tone"})
            time.sleep(0.3)
            sent = 0
            for n in range(100):
                frame = _st.pack("<%dh" % 320, *[int(12000 * math.sin(2 * math.pi * 880 * (n * 320 + i) / 16000)) for i in range(320)])
                for x in targets:
                    if self._wire_send(x, binary=x.encrypt_audio(frame)):
                        sent += 1
                time.sleep(0.02)
            log("test tone sent %d frame(s) to %d session(s)" % (sent, len(targets)))
        threading.Thread(target=_run, daemon=True).start()

    def tone_watch_loop(self):
        """Gateway-app Send Tone: helper touches the file, bridge sends.
        Seed initial mtime on startup (None if absent) so the VERY FIRST
        tap sends the tone instead of silently priming _tone_mtime."""
        tone_path = "/var/jb/tmp/simrelay_test_tone"
        try:
            _tone_mtime = os.path.getmtime(tone_path)
        except OSError:
            _tone_mtime = None
        while True:
            try:
                _m = os.path.getmtime(tone_path)
                if _m != _tone_mtime:
                    _tone_mtime = _m
                    log("test tone requested from gateway app")
                    self.send_test_tone()
            except OSError:
                pass
            time.sleep(0.5)

    def audio_loop(self):
        """Read downlink PCM from the tweak's audio socket and forward it
        encrypted to the call owner only."""
        while True:
            if not self.audio.ensure():
                time.sleep(1.0)
                continue
            sock = self.audio.sock
            buf = b""
            try:
                while True:
                    chunk = sock.recv(4096)
                    if not chunk:
                        raise OSError("eof")
                    buf += chunk
                    while len(buf) >= FRAME_BYTES:
                        frame, buf = buf[:FRAME_BYTES], buf[FRAME_BYTES:]
                        self.on_downlink(frame)
            except Exception as e:
                log("audio socket closed (%s) - reconnecting" % e)
                self.audio.drop(sock)
                time.sleep(0.5)

    def audio_session_for(self, owner):
        """ONE session for owner audio: local preferred, else relay.
        Sending the same frame on both paths duplicates voice on XS
        (broken/delayed, then backlog-cap silence)."""
        with self.lock:
            local = [x for x in self.local_sessions.values() if x.authed and x.device_id == owner]
            relay = [x for x in self.sessions.values() if x.via_relay and x.authed and x.device_id == owner]
        if local: return local[-1], "local"
        if relay: return relay[-1], "internet-relay"
        return None, "none"

    def on_downlink(self, frame):
        with self.lock:
            owner = self.call.get("ownerId")
            active = self.call.get("state") in ("active", "holding", "dialing")
        if not owner:
            if not getattr(self, "_no_owner_logged", False):
                self._no_owner_logged = True
                log("Privacy: downlink frame with no call owner — sent to nobody")
            return
        if not active:
            return
        if len(frame) != FRAME_BYTES:
            log("DIAG downlink frame bytes=%d (want 640)" % len(frame))
        if self.audio_down == 0:
            log("first downlink frame +%.2fs bytes=%d" % (
                time.time() - self.dial_started_at if self.dial_started_at else -1, len(frame)))
        self.audio_down += 1
        import struct as _st2
        _pk = max((abs(x) for x in _st2.unpack("<%dh" % (len(frame)//2), frame)), default=0)
        if _pk > self.down_peak: self.down_peak = _pk
        if _pk < 50: self.down_silent += 1
        self.last_down_at = time.time()
        self.down_recent = [x for x in getattr(self, "down_recent", []) if self.last_down_at - x[0] <= 10]
        self.down_recent.append((self.last_down_at, _pk))
        if self.audio_down % 250 == 0:
            import struct as _st; _s=_st.unpack("<%dh"%(len(frame)//2),frame); log("audio downlink forwarded=%d uplink=%d peak=%d owner=%s path=%s" % (self.audio_down, self.audio_up, max((abs(x) for x in _s),default=0), owner, self.audio_path_name))
        sess, path = self.audio_session_for(owner)
        if sess is None:
            # Owner identity changed (reinstall/new deviceId) but exactly
            # one authed phone is connected: adopt it as owner instead of
            # dropping every downlink frame (XS silent, 7 clear).
            with self.lock:
                cands = [x for x in list(self.local_sessions.values()) + list(self.sessions.values()) if x.authed]
                uniq = {x.device_id: x for x in cands}
            if len(uniq) == 1:
                only = next(iter(uniq.values()))
                log("downlink owner %s has no session; adopting sole authed client %s" % (owner, only.device_id))
                with self.lock:
                    self.call["ownerId"] = only.device_id
                owner = only.device_id
                sess, path = self.audio_session_for(owner)
                self.broadcast_call_state(self.call.get("state"), self.call.get("number",""), self.call.get("name",""), owner)
        self.audio_path_name = path
        if sess is None:
            if self.audio_down % 250 == 1:
                log("downlink owner %s has no authed session - frame dropped" % owner)
            return
        try:
            self._wire_send(sess, binary=sess.encrypt_audio(frame))
        except Exception as e:
            log("audio send failed: %s" % e)

    # -- local WebSocket server (port 8765) --------------------------------
    def local_loop(self):
        while True:
            srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            try:
                srv.bind(("0.0.0.0", self.local_port))
                srv.listen(8)
            except OSError as e:
                log("local server bind failed: %s" % e)
                srv.close()
                time.sleep(5)
                continue
            log("local WebSocket server on port %d" % self.local_port)
            while True:
                try:
                    conn, addr = srv.accept()
                except OSError:
                    srv.close()
                    time.sleep(1)
                    break
                conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                threading.Thread(target=self.serve_local, args=(conn, addr,),
                                 daemon=True).start()

    def serve_local(self, conn, addr):
        ws = None
        try:
            ws = ws_accept(conn)
            gw_salt = os.urandom(16)
            nonce = b64e(os.urandom(16))
            with self.lock:
                self.pending_local[ws] = (gw_salt, nonce)
                self.pending_seen["local:"+str(_ws_key(ws))] = time.time()
            ws.send_text(json.dumps({"type": "hello2", "v": 2,
                                     "gwSalt": b64e(gw_salt), "nonce": nonce,
                                     "gwVersion": GW_VERSION},
                                    separators=(",", ":")))
            while True:
                kind, payload = ws.recv()
                if kind == "text":
                    self.on_text(ws, payload.decode("utf-8", "replace"), False)
                else:
                    self.on_binary(ws, payload, False)
        except Exception as e:
            if ws is not None:
                log("local client %s disconnected: %s" % (addr[0], e))
        finally:
            with self.lock:
                self.pending_local.pop(ws, None)
                self.pending_seen.pop("local:"+str(_ws_key(ws)), None)
                self.local_sessions.pop(_ws_key(ws), None)
            if ws is not None:
                ws.close()
            try:
                conn.close()
            except Exception:
                pass
            self.broadcast_status()

    def _on_enc_local(self, ws, o):
        with self.lock:
            sess = self.local_sessions.get(_ws_key(ws))
        if sess is None or sess.device_id != (o.get("d") or ""):
            return
        plain = sess.decrypt_text(o.get("n", ""), o.get("c", ""))
        if plain is None and not sess.authed and sess.fallback is not None:
            fb = sess.fallback
            sess.fallback = None
            retry = Session(sess.device_id, sess.device_name, sess.transport,
                            fb, sess.auth_nonce, False, ws=ws)
            retry.strong = False
            with self.lock:
                self.local_sessions[_ws_key(ws)] = retry
            sess = retry
            plain = sess.decrypt_text(o.get("n", ""), o.get("c", ""))
        if plain is None:
            now = time.time()
            key = "local:%s" % sess.device_id
            if now - self._decrypt_fail.get(key, 0) >= 30:
                self._decrypt_fail[key] = now
                log("encrypted message failed verification (local) - pairing secret mismatch or wrong code (dropped)")
                if not sess.authed:
                    self.send_plain(json.dumps({"type": "error", "d": sess.device_id,
                        "message": "Pairing failed - the gateway pairing secret changed. Scan the new QR on the gateway."},
                        separators=(",", ":")), False, ws)
            return
        try:
            self.on_inner(sess, json.loads(plain))
        except Exception:
            pass

    # -- internet relay client ---------------------------------------------
    def relay_loop(self):
        if not self.relay:
            log("no relay URL configured — internet path disabled")
            return
        url = self.relay.rstrip("/") + "/?room=" + urllib.parse.quote(self.code) \
            + "&role=gateway"
        while True:
            replaced = False
            try:
                ws = ws_connect(url)
                with self.relay_lock:
                    self.relay_ws = ws
                self.relay_attempt = 0
                self.relay_connected_at = time.time()
                self.relay_last_error = ""
                log("internet relay connected (encrypted protocol v2)")
                self.broadcast_status()
                # Keepalive watchdog: a half-open socket (NAT/CF drop,
                # Wi-Fi change) used to block recv() forever with no
                # timeout - Doctor said connected, XS internet hello
                # blackholed. Ping every 15s; no frame/pong for 45s =
                # dead, close it so this loop reconnects.
                def _relay_watchdog(ws=ws):
                    while not ws.closed:
                        time.sleep(15)
                        if ws.closed:
                            return
                        if relay_stale(ws.last_rx, time.time()):
                            log("internet relay dead (no frame/pong 45s) - reconnecting")
                            self.relay_last_error = "dead socket (no pong 45s)"
                            try:
                                ws.sock.close()
                            except Exception:
                                pass
                            return
                        try:
                            ws.send_ping()
                            # App-level keepalive too: Cloudflare
                            # hibernation may not answer protocol
                            # pings, and a no-pong watchdog then
                            # reconnect-cycled the gateway every ~60s,
                            # orphaning XS internet sessions. The
                            # worker replies sr_pong to the sender.
                            ws.send_text('{"type":"sr_ping"}')
                        except Exception:
                            try:
                                ws.sock.close()
                            except Exception:
                                pass
                            return
                threading.Thread(target=_relay_watchdog, daemon=True).start()
                while True:
                    kind, payload = ws.recv()
                    if kind == "text":
                        self.on_text(ws, payload.decode("utf-8", "replace"), True)
                    else:
                        self.on_binary(ws, payload, True)
            except Exception as e:
                msg = str(e)
                self.relay_last_error = msg
                if "1012" in msg:
                    replaced = True
                    log("internet relay replaced by ANOTHER gateway with the same pairing code (1012) - only one gateway per code; waiting 30s before retry so the two do not fight")
                elif "CERTIFICATE_VERIFY_FAILED" in msg:
                    log("internet relay closed: %s — install 'ca-certificates' in Sileo!" % msg)
                else:
                    log("internet relay closed: %s" % msg)
            with self.relay_lock:
                if self.relay_ws is not None:
                    self.relay_ws.closed = True
                    try:
                        self.relay_ws.sock.close()
                    except Exception:
                        pass
                self.relay_ws = None
            # drop internet sessions; they re-auth on reconnect
            with self.lock:
                for dev in [d for d, s in self.sessions.items() if s.via_relay]:
                    self.sessions.pop(dev, None)
            ceiling = min(30000, 1000 * (2 ** min(self.relay_attempt, 10)))
            self.relay_attempt += 1
            delay = ceiling / 2 + secrets.randbelow(1000) / 1000 * (ceiling / 2)
            if replaced:
                delay = 30000
            log("relay reconnect in %.1fs (attempt %d)"
                % (delay / 1000, self.relay_attempt))
            time.sleep(delay / 1000)

    def gate_loop(self):
        """Normal-call bypass gate (urgent 2026-12-23): hook is pure
        pass-through unless this flag is fresh. Touch it (heartbeat)
        ONLY while an XS-owned relay call is dialing/ringing/active/
        holding and the kill-switch bypass file is absent. Normal
        calls on the iPhone 7 (no owner) never set it; a crashed
        bridge lets it go stale (>5s) and normal audio restores."""
        flag = "/var/jb/tmp/simrelay_relay_active"
        bypass = "/var/jb/tmp/simrelay_bypass"
        self._bypass = False
        was = None
        while True:
            try:
                self._cleanup_stale_call("gate")
                self._bypass = os.path.exists(bypass)
                with self.lock:
                    st = self.call.get("state")
                    dial_age = time.time() - self.dial_started_at if self.dial_started_at else 999
                    # Normal-call priority: an unconfirmed dialing/
                    # ringing state older than 45s is a dead relay
                    # attempt, NOT a live call. Clear it so the gate
                    # returns to BYPASS and a normal iPhone 7 call is
                    # never zeroed/injected (Call Failed 2026-12-25).
                    if st in ("dialing", "ringing") and not self.call_live_confirmed and dial_age > 45:
                        pass  # handled by _cleanup_stale_call below
                    active = (bool(self.call.get("ownerId")) and
                              (st in ("dialing", "ringing") or
                               (st in ("active", "holding") and self.call_live_confirmed)))
                active = active and not self._bypass
                if active:
                    with open(flag, "w") as f:
                        f.write(str(int(time.time())))
                    os.chmod(flag, 0o666)
                else:
                    try:
                        os.unlink(flag)
                    except OSError:
                        pass
                if active != was:
                    log("relay audio gate %s (owner=%s state=%s bypass=%s) - %s" % (
                        "ACTIVE" if active else "BYPASS",
                        self.call.get("ownerId") or "none",
                        self.call.get("state"), self._bypass,
                        "XS owns call" if active else
                        "normal iPhone 7 calls untouched"))
                    was = active
            except Exception as e:
                log("gate loop error: %s" % e)
            try: self.publish_client_status()
            except Exception: pass
            time.sleep(1.0)

    def start(self):
        for target in (self.ctrl_loop, self.audio_loop, self.device_loop, self.local_loop,
                       self.relay_loop, self.gate_loop, self.tone_watch_loop):
            threading.Thread(target=target, daemon=True).start()


def _ws_key(ws):
    if ws is None:
        return 0
    return id(ws)


# ---------------------------------------------------------------------------
# Config + entry point
# ---------------------------------------------------------------------------

def load_config():
    cfg = {}
    try:
        with open(CONFIG_PATH, "r", encoding="utf-8") as f:
            cfg = json.load(f)
    except FileNotFoundError:
        pass
    except Exception as e:
        # NEVER regenerate code/secret over a corrupt config: that
        # silently breaks XS pairing. Preserve the file, run with
        # temporary values, Doctor/re-pair is then explicit.
        log("config read failed (%s) — preserving file, NOT overwriting pairing secret" % e)
        try:
            os.replace(CONFIG_PATH, CONFIG_PATH + ".bad")
            log("corrupt config moved to %s.bad" % CONFIG_PATH)
        except OSError:
            return {"code": "TEMP0000", "secret": "", "relay": DEFAULT_RELAY, "_config_corrupt": True}
    changed = False
    if not cfg.get("code"):
        cfg["code"] = "".join(secrets.choice(CODE_CHARS) for _ in range(8))
        changed = True
    else:
        norm = str(cfg["code"]).strip().upper()
        if norm != cfg["code"]:
            cfg["code"] = norm
            changed = True
    if "secret" not in cfg or not cfg.get("secret"):
        cfg["secret"] = secrets.token_hex(16)
        changed = True
    if not cfg.get("relay"):
        cfg["relay"] = DEFAULT_RELAY
        changed = True
    if changed:
        try:
            os.makedirs(os.path.dirname(CONFIG_PATH), exist_ok=True)
            tmp = CONFIG_PATH + ".tmp"
            with open(tmp, "w", encoding="utf-8") as f:
                json.dump(cfg, f, indent=2)
            os.replace(tmp, CONFIG_PATH)
            try:
                os.chmod(CONFIG_PATH, 0o600)
            except OSError:
                pass
            log("created gateway config at %s" % CONFIG_PATH)
        except Exception as e:
            log("could not save config (%s) — pairing values are temporary" % e)
    return cfg


def main():
    try:
        if os.path.getsize(LOG_PATH) > 262144:
            open(LOG_PATH, "w").close()  # purge old logs (leaked secret)
    except OSError:
        pass
    cfg = load_config()
    log("SIM Relay iPhone 7 bridge %s starting (protocol v2)" % GW_VERSION)
    host = cfg.get("host") or ""
    if not host:
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.connect(("192.0.2.1", 9))
            host = s.getsockname()[0]
            s.close()
        except Exception:
            host = "127.0.0.1"
    log("pairing code=%s  relay=%s" % (cfg["code"], cfg.get("relay")))
    log("QR payload ready in gateway app (secret not logged)")
    bridge = Bridge(cfg)
    bridge.start()
    while True:
        time.sleep(3600)


if __name__ == "__main__":
    main()
