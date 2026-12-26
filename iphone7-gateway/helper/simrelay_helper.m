// simrelay-helper — root LaunchDaemon (installed by the tweak .deb).
// Persona-override spawn from the TrollStore app is DENIED on device
// (Operation not permitted, uid 501), so all root work goes through here.
// Unix socket /var/jb/tmp/simrelay_helper.sock, owner root:mobile 0660,
// peer uid must be 0 or 501. One JSON line in, one JSON line out:
//   {"cmd":"ping"|"status"|"config"|"logs"|"start_bridge"|"stop_bridge"|
//          "restart_bridge"|"restart_daemons"|"install_repair",
//    "deb":path,"bridge":path,"plist":path,"script":path}
// Response: {"ok":bool,"output":"...","config":{...}|null}
// Secret is returned only inside config to the local app (needed for QR);
// never logged.
#import <Foundation/Foundation.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <spawn.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>
#include <stdlib.h>
#include <signal.h>
#include <fcntl.h>
extern char **environ;
#define SOCK "/var/jb/tmp/simrelay_helper.sock"

static NSString *runShell(NSString *script, int *exitOut) {
    int fds[2]; if (pipe(fds)) { *exitOut = -1; return @"pipe failed"; }
    NSString *sh = [[NSFileManager defaultManager] isExecutableFileAtPath:@"/var/jb/bin/sh"]
        ? @"/var/jb/bin/sh" : @"/bin/sh";
    NSString *wrapped = [NSString stringWithFormat:
        @"export PATH=/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin; %@", script];
    char *argv[] = {(char *)sh.UTF8String, "-c", (char *)wrapped.UTF8String, NULL};
    posix_spawn_file_actions_t act; posix_spawn_file_actions_init(&act);
    posix_spawn_file_actions_adddup2(&act, fds[1], 1);
    posix_spawn_file_actions_adddup2(&act, fds[1], 2);
    posix_spawn_file_actions_addclose(&act, fds[0]);
    posix_spawn_file_actions_addclose(&act, fds[1]);
    pid_t pid = 0;
    int rc = posix_spawn(&pid, sh.UTF8String, &act, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&act);
    close(fds[1]);
    if (rc) { close(fds[0]); *exitOut = -1;
        return [NSString stringWithFormat:@"spawn failed: %s", strerror(rc)]; }
    NSMutableData *data = [NSMutableData data];
    char buf[8192]; ssize_t n;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:240];
    int flags = fcntl(fds[0], F_GETFL, 0); fcntl(fds[0], F_SETFL, flags | O_NONBLOCK);
    int status = 0; BOOL reaped = NO;
    while ([deadline timeIntervalSinceNow] > 0) {
        while ((n = read(fds[0], buf, sizeof(buf))) > 0) {
            if (data.length < 262144) [data appendBytes:buf length:(NSUInteger)n];
        }
        if (waitpid(pid, &status, WNOHANG) == pid) { reaped = YES; break; }
        usleep(100000);
    }
    if (!reaped) { kill(pid, SIGKILL); waitpid(pid, &status, 0); }
    while ((n = read(fds[0], buf, sizeof(buf))) > 0)
        if (data.length < 262144) [data appendBytes:buf length:(NSUInteger)n];
    close(fds[0]);
    *exitOut = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    // Logs can contain raw non-UTF-8 bytes (e.g. %c audio subtypes).
    // A nil decode used to return @"", which made the whole status
    // output empty (Bridge daemon row blank). Fall back to Latin-1,
    // which always succeeds.
    NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!s) s = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    return s ?: @"";
}
static NSString *q(NSString *s) {
    return [NSString stringWithFormat:@"'%@'",
        [s stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]];
}
static BOOL safePath(NSString *p, NSArray<NSString *> *names) {
    if (![p isKindOfClass:[NSString class]] || p.length > 512) return NO;
    if (![names containsObject:p.lastPathComponent]) return NO;
    return [p hasPrefix:@"/var/containers/"] || [p hasPrefix:@"/private/var/containers/"] ||
           [p hasPrefix:@"/var/jb/tmp/"] || [p hasPrefix:@"/var/mobile/"];
}
static NSDictionary *readConfig(void) {
    NSData *d = [NSData dataWithContentsOfFile:@"/var/jb/etc/simrelay/gateway.json"];
    if (!d) return nil;
    id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    return [o isKindOfClass:[NSDictionary class]] ? o : nil;
}
static NSString *sr_doctor_script(void) {
    return @"/var/jb/usr/bin/python3 - <<'PY'\n"
        "import json, os, socket, ssl, subprocess, time\n"
        "def tcp_json(port, send=None, want_event=None, timeout=2.5):\n"
        "    try:\n"
        "        s = socket.create_connection(('127.0.0.1', port), timeout=timeout)\n"
        "        s.settimeout(timeout)\n"
        "        if send is not None:\n"
        "            s.sendall((send + '\\n').encode())\n"
        "        data = b''\n"
        "        last_j = None\n"
        "        while len(data) < 262144:\n"
        "            try:\n"
        "                c = s.recv(4096)\n"
        "            except socket.timeout:\n"
        "                break\n"
        "            if not c: break\n"
        "            data += c\n"
        "            while b'\\n' in data:\n"
        "                raw_line, data = data.split(b'\\n', 1)\n"
        "                line = raw_line.decode('utf-8', 'replace').strip()\n"
        "                if not line.startswith('{'): continue\n"
        "                try:\n"
        "                    j = json.loads(line)\n"
        "                    last_j = j\n"
        "                    if want_event is None or j.get('event') == want_event:\n"
        "                        s.close()\n"
        "                        return j\n"
        "                except Exception:\n"
        "                    pass\n"
        "        s.close()\n"
        "        if last_j is not None: return last_j\n"
        "        try:\n"
        "            return json.loads(data.decode('utf-8', 'replace').strip())\n"
        "        except Exception:\n"
        "            pass\n"
        "        return {'raw': data.decode('utf-8', 'replace')[:200]}\n"
        "    except Exception as e:\n"
        "        return {'error': str(e)}\n"
        "culprits = []\n"
        "print('=== DOCTOR VERDICT ===')\n"
        "ctrl = tcp_json(18765, '{\"cmd\":\"diag\"}', want_event='diag')\n"
        "sb = tcp_json(18767, 'ping')\n"
        "aud = tcp_json(18769, None)\n"
        "if 'pid' not in aud:\n"
        "    aud = tcp_json(18769, None)\n"
        "if 'error' in ctrl or ctrl.get('event') != 'diag':\n"
        "    print('FAIL [ctrl 18765] callservicesd hook NOT listening / no diag JSON:', ctrl.get('error', 'raw reply %r' % (ctrl.get('raw'),)))\n"
        "    culprits.append('callservicesd hook down or no diag JSON -> tap Doctor again; if repeated tap Repair, or Userspace Reboot')\n"
        "else:\n"
        "    print('OK   [ctrl 18765] callservicesd pid=%s clients=%s callStatus=%s lastDial=%s/%sms (%s)' % (ctrl.get('pid'), ctrl.get('ctrlClients'), ctrl.get('callStatus'), ctrl.get('lastDialPath'), ctrl.get('lastDialMs'), ctrl.get('lastDialDetail')))\n"
        "    if ctrl.get('sb18767Ok') is False:\n"
        "        culprits.append('SpringBoard 18767 unreachable from callservicesd -> dialing falls back to broken TU path (~30s/silent fail)')\n"
        "if 'error' in sb or 'pid' not in sb:\n"
        "    print('FAIL [tel  18767] SpringBoard hook NOT listening / no JSON:', sb.get('error', 'raw reply %r' % (sb.get('raw'),)))\n"
        "    culprits.append('SpringBoard hook missing (18767) or no JSON -> tap Doctor again; if repeated tap Respring or Userspace Reboot so tel: dialing works')\n"
        "else:\n"
        "    print('OK   [tel  18767] SpringBoard pid=%s lastTelMs=%s lastTelResult=%s' % (sb.get('pid'), sb.get('lastTelMs'), sb.get('lastTelResult')))\n"
        "    tms = sb.get('lastTelMs', -1)\n"
        "    if isinstance(tms, int) and tms >= 3000:\n"
        "        culprits.append('SpringBoard tel open took %dms (async dial should be <3s; check async-tel-open log)' % tms)\n"
        "if 'error' in aud or 'pid' not in aud:\n"
        "    print('FAIL [audio 18769] mediaserverd diag NOT listening (old .deb or hook not loaded):', aud.get('error', 'no JSON in reply'))\n"
        "    culprits.append('mediaserverd diag probe got no JSON (%s) -> tap Doctor again; if repeated, install 0.7.13 deb + Userspace Reboot' % aud.get('error', 'empty/raw reply'))\n"
        "else:\n"
        "    print('OK   [audio 18769] mediaserverd pid=%s hooks=0x%x renders=%s bridgeConn=%s drops=%s feeders=%s(active=%s)' % (aud.get('pid'), aud.get('hookMask',0), aud.get('renderCalls'), aud.get('bridgeConnected'), aud.get('bridgeDisconnects'), aud.get('feederCount'), aud.get('feederActive')))\n"
        "    print('     gate: relayActive=%s bypassFile=%s flagFile=%s flagAge=%ss statErr=(b=%s,f=%s) diag=%s tone=%s' % (aud.get('relayActive'), aud.get('bypassFile'), aud.get('flagFile'), aud.get('flagAgeSec'), aud.get('statBypassErrno'), aud.get('statFlagErrno'), aud.get('diag'), aud.get('diagTone')))\n"
        "    print('     pcm:  downFrames=%s downPeak=%s upFrames=%s upPeak=%s sel=%s:%s(%s) fmt=%sHz/%sch/%sb' % (aud.get('downFrames'), aud.get('downPeak'), aud.get('upFrames'), aud.get('upPeak'), aud.get('selectedSubtype'), aud.get('selectedBus'), aud.get('selectedUnit'), aud.get('fmtRate'), aud.get('fmtCh'), aud.get('fmtBits')))\n"
        "    recent = lambda k: isinstance(aud.get(k), int) and 0 <= aud.get(k) < 15000\n"
        "    flowing = aud.get('bridgeConnected') is True and (recent('lastAudibleAgoMs') or recent('lastLoudAgoMs') or recent('lastUplinkAgoMs'))\n"
        "    if flowing:\n"
        "        print('     audio FLOWING NOW (down=%s up=%s) - hook/bind/bridge culprits suppressed, proof over probe' % (aud.get('downFrames'), aud.get('upFrames')))\n"
        "    elif (aud.get('downFrames') or 0) > 0 or (aud.get('upFrames') or 0) > 0:\n"
        "        print('     audio frames are from an earlier call (not flowing now) - hook/bind/bridge still checked')\n"
        "    if not flowing and aud.get('hookMask') == 0:\n"
        "        culprits.append('AudioUnit hooks not installed yet (hookMask=%s attempts=%s) - v0.5.23 retries automatically; if stuck >1min tap Repair Helper + Sockets (end call first)' % (aud.get('hookMask'), aud.get('hookAttempts')))\n"
        "    if not flowing and isinstance(aud.get('hookMask'), int) and aud.get('hookMask') != 0 and not (aud.get('hookMask') & 1):\n"
        "        culprits.append('AudioUnitRender hook missing (hookMask=0x%x) - capture cannot work; end call then tap Repair Helper + Sockets' % aud.get('hookMask'))\n"
        "    if not flowing and aud.get('bind18766') is False:\n"
        "        culprits.append('audio port 18766 not bound yet errno=%s (48=old mediaserverd still holds it) - retrying automatically; end call then Repair if stuck' % aud.get('bindErr18766'))\n"
        "    if not flowing and aud.get('bind18768') is False:\n"
        "        culprits.append('feeder port 18768 not bound yet errno=%s - retrying automatically; end call then Repair if stuck' % aud.get('bindErr18768'))\n"
        "    if aud.get('bypassFile'):\n"
        "        culprits.append('KILL SWITCH ON (/var/jb/tmp/simrelay_bypass exists) -> tap Relay Audio ON')\n"
        "    if (isinstance(aud.get('statBypassErrno'), int) and aud.get('statBypassErrno') not in (0, 2)) or (isinstance(aud.get('statFlagErrno'), int) and aud.get('statFlagErrno') not in (0, 2)):\n"
        "        culprits.append('mediaserverd sandbox blocked stat() on /var/jb/tmp (errno b=%s f=%s) -> gate stuck BYPASS!' % (aud.get('statBypassErrno'), aud.get('statFlagErrno')))\n"
        "    if not flowing and aud.get('bridgeConnected') is False:\n"
        "        culprits.append('Bridge is NOT connected to audio port 18766 -> restart bridge and check bridge log')\n"
        "    if aud.get('diag'):\n"
        "        culprits.append('Diag ON disables audio zero/inject -> turn Diag OFF after testing')\n"
        "    if aud.get('diagTone'):\n"
        "        culprits.append('Diag Tone ON replaces XS mic with 880Hz -> tap Diag Tone OFF')\n"
        "    units = aud.get('units') or []\n"
        "    if units:\n"
        "        print('     recent units (%d):' % len(units))\n"
        "        for u in units[:12]:\n"
        "            print('       %s bus=%s %sHz/%sch/%sb renders=%s peak=%s recent=%s sel=%s' % (u.get('subtype'), u.get('bus'), u.get('rate'), u.get('ch'), u.get('bits'), u.get('renders'), u.get('peak'), u.get('recent'), u.get('selected')))\n"
        "    elif aud.get('relayActive'):\n"
        "        culprits.append('Relay gate ACTIVE but zero audio units rendered in last 30s')\n"
        "try:\n"
        "    ctx = ssl.create_default_context()\n"
        "    dv = ssl.get_default_verify_paths()\n"
        "    has_ca = bool((dv.cafile and os.path.exists(dv.cafile)) or (dv.capath and os.path.isdir(dv.capath)))\n"
        "    print('%s [TLS  CA  ] cafile=%s capath=%s' % ('OK  ' if has_ca else 'WARN', dv.cafile, dv.capath))\n"
        "    if not has_ca:\n"
        "        culprits.append('No Python CA bundle found -> WSS internet relay may fail CERTIFICATE_VERIFY_FAILED (install ca-certificates in Sileo)')\n"
        "except Exception as e:\n"
        "    print('WARN [TLS  CA  ]', e)\n"
        "try:\n"
        "    cfg = json.load(open('/var/jb/etc/simrelay/gateway.json'))\n"
        "    code = str(cfg.get('code', ''))\n"
        "    if len(code) != 8 or code != code.upper():\n"
        "        culprits.append('Pairing code %r is not 8 uppercase chars (Cloudflare Worker rejects it!)' % code)\n"
        "    print('OK   [config   ] code=%s relay=%s secret=%s' % (code, cfg.get('relay'), 'present' if cfg.get('secret') else 'MISSING'))\n"
        "except Exception as e:\n"
        "    print('FAIL [config   ]', e)\n"
        "    culprits.append('gateway.json missing/unreadable -> Start Bridge')\n"
        "try:\n"
        "    txt = open('/var/jb/tmp/simrelay_bridge.log', encoding='utf-8', errors='replace').read()\n"
        "    tail = txt[-12000:]\n"
        "    for pat, msg in [\n"
        "        ('CERTIFICATE_VERIFY_FAILED', 'Bridge TLS failed (install ca-certificates in Sileo)'),\n"
        "        ('handshake rejected', 'Relay rejected bridge connection (check pairing code/relay URL)'),\n"
        "        ('failed verification', 'XS pairing secret mismatch -> re-pair XS with QR'),\n"
        "        ('no call owner', 'Downlink arrived with NO call owner -> dial from XS, not GatewayApp Dial Test'),\n"
        "    ]:\n"
        "        if pat in tail:\n"
        "            ok_after = max(tail.rfind('Paired iPhone'), tail.rfind('auth_ok'), tail.rfind('connected'), tail.rfind('audio downlink forwarded'))\n"
        "            if ok_after > tail.rfind(pat):\n"
        "                continue  # stale: pairing/relay/audio succeeded after this log line\n"
        "            culprits.append(msg)\n"
        "except Exception:\n"
        "    pass\n"
        "if culprits:\n"
        "    print('--- CULPRITS FOUND (%d) ---' % len(culprits))\n"
        "    for i, c in enumerate(culprits, 1):\n"
        "        print('  %d. %s' % (i, c))\n"
        "else:\n"
        "    print('--- NO OBVIOUS CULPRIT IN IDLE CHECK ---')\n"
        "    print('  If call audio is still silent, tap Doctor AGAIN while a call from XS is active.')\n"
        "PY\n";
}

static NSDictionary *handle(NSDictionary *req) {
    NSString *cmd = req[@"cmd"];
    int ex = 0; NSString *out = @""; BOOL ok = YES;
    if ([cmd isEqualToString:@"ping"]) {
        out = [NSString stringWithFormat:@"helper alive uid=%d pid=%d helperVersion=3 cmds=ping,doctor,config,status,logs,start_bridge,stop_bridge,restart_bridge,restart_daemons,restart_springboard,repair_all,ensure_all,install_repair,rotate_secret,userspace_reboot,bypass_on,bypass_off,diag_on,diag_off,diag_tone_on,diag_tone_off,test_tone", getuid(), getpid()];
    } else if ([cmd isEqualToString:@"doctor"]) {
        out = runShell(sr_doctor_script(), &ex);
        ok = (ex == 0);
    } else if ([cmd isEqualToString:@"config"]) {
        NSDictionary *c = readConfig();
        return @{@"ok": @(c != nil), @"output": c ? @"config read by helper" :
                 @"gateway.json missing/unreadable even as root - bridge has not created it yet",
                 @"config": c ?: [NSNull null]};
    } else if ([cmd isEqualToString:@"status"] || [cmd isEqualToString:@"logs"]) {
        // NEVER probe audio port 18766 (use read-only diag port 18769)!
        NSString *script = [NSString stringWithFormat:
            @"echo \"helper uid=$(id -u)\"; "
            "echo '== bridge launchctl'; launchctl print system/com.simrelay.bridge 2>&1 | head -n 25; "
            "echo '== helper launchctl'; launchctl print system/com.simrelay.helper 2>&1 | head -n 12; "
            "echo '== dpkg'; /var/jb/usr/bin/dpkg-query -W -f='${Package} ${Version} ${Status}\\n' com.simrelay.iphone7gateway 2>&1; "
            "echo '== audio gate'; ls -la /var/jb/tmp/simrelay_bypass /var/jb/tmp/simrelay_relay_active /var/jb/tmp/simrelay_diag /var/jb/tmp/simrelay_diag_tone 2>&1; "
            "echo '== sockets (non-destructive)'; /var/jb/usr/bin/python3 -c \"import socket; [print('LEG',n,'tcp',p,'OK' if socket.socket().connect_ex(('127.0.0.1',p))==0 else 'MISSING') for n,p in [('ctrl',18765),('tel-sb',18767),('audio-diag',18769)]]\" 2>&1; "
            "echo '== doctor'; %@ "
            "echo '== hook log'; tail -n 50 /var/jb/tmp/simrelay_hook.log /tmp/simrelay_hook.log 2>&1; "
            "echo '== postinst log'; tail -n 20 /var/jb/tmp/simrelay_postinst.log 2>&1; "
            "echo '== bridge log'; tail -n 60 /var/jb/tmp/simrelay_bridge.log 2>&1",
            sr_doctor_script()];
        out = runShell(script, &ex);
        ok = (ex == 0);
    } else if ([cmd isEqualToString:@"start_bridge"] || [cmd isEqualToString:@"restart_bridge"]) {
        out = runShell(@"launchctl bootstrap system /var/jb/Library/LaunchDaemons/com.simrelay.bridge.plist 2>&1; "
            "launchctl kickstart -k system/com.simrelay.bridge 2>&1; sleep 2; "
            "launchctl print system/com.simrelay.bridge 2>&1 | head -n 25; "
            "tail -n 20 /var/jb/tmp/simrelay_bridge.log 2>&1", &ex);
        ok = [out containsString:@"com.simrelay.bridge"];
    } else if ([cmd isEqualToString:@"stop_bridge"]) {
        out = runShell(@"launchctl bootout system/com.simrelay.bridge 2>&1; echo \"[bootout exit $?]\"; sleep 1; "
            "launchctl print system/com.simrelay.bridge 2>&1 | head -n 5", &ex);
        ok = YES;
    } else if ([cmd isEqualToString:@"restart_daemons"]) {
        out = runShell(@"killall -9 callservicesd mediaserverd 2>&1; sleep 3; "
            "/var/jb/usr/bin/python3 -c \"import socket; [print('LEG',n,'tcp',p,'OK' if socket.socket().connect_ex(('127.0.0.1',p))==0 else 'MISSING') for n,p in [('ctrl',18765),('tel-sb',18767),('audio-diag',18769)]]\" 2>&1; "
            "tail -n 20 /var/jb/tmp/simrelay_hook.log 2>&1", &ex);
        ok = [out containsString:@"LEG ctrl tcp 18765 OK"];
    } else if ([cmd isEqualToString:@"restart_springboard"]) {
        out = runShell(@"echo 'Respringing SpringBoard so port 18767 loads...'; "
            "nohup sh -c 'sleep 1; (command -v sbreload >/dev/null 2>&1 && sbreload) || killall -9 SpringBoard' >/dev/null 2>&1 & echo started", &ex);
        ok = YES;
    } else if ([cmd isEqualToString:@"repair_all"]) {
        // One-tap repair: bootstrap/kickstart bridge, restart callservicesd +
        // mediaserverd, probe NON-DESTRUCTIVE ports (18765, 18767, 18769),
        // then print exact culprit report.
        NSString *script = [NSString stringWithFormat:
            @"echo \"repair uid=$(id -u)\"; "
            "mkdir -p /var/jb/tmp /var/jb/etc/simrelay; "
            "[ -s /var/jb/Library/MobileSubstrate/DynamicLibraries/SimRelayHook.dylib ] || echo 'LEG tweak dylib MISSING/EMPTY - reinstall deb in Sileo'; "
            "echo '== dpkg state'; /var/jb/usr/bin/dpkg-query -W -f='${Package} ${Version} ${Status}\\n' com.simrelay.iphone7gateway 2>&1; "
            "echo '== bootstrap helper'; launchctl bootstrap system /var/jb/Library/LaunchDaemons/com.simrelay.helper.plist 2>&1; echo \"[bootstrap helper exit $?]\"; "
            "echo '== bootstrap bridge'; launchctl bootstrap system /var/jb/Library/LaunchDaemons/com.simrelay.bridge.plist 2>&1; echo \"[bootstrap bridge exit $?]\"; "
            "launchctl kickstart -k system/com.simrelay.bridge 2>&1; echo \"[kickstart bridge exit $?]\"; "
            "echo '== restart callservicesd/mediaserverd'; killall -9 callservicesd mediaserverd 2>&1; "
            "for i in $(seq 1 30); do sleep 1; /var/jb/usr/bin/python3 -c \"import socket,sys; sys.exit(0 if all(socket.socket().connect_ex(('127.0.0.1',p))==0 for p in (18765,18769)) else 1)\" && break; done; "
            "echo '== doctor after repair'; %@ "
            "echo '== verdict'; "
            "/var/jb/usr/bin/python3 -c \"import socket; print('LEG ctrl tcp OK' if socket.socket().connect_ex(('127.0.0.1',18765))==0 else 'LEG ctrl tcp MISSING - tweak not injected into callservicesd')\"; "
            "/var/jb/usr/bin/python3 -c \"import socket; print('LEG audio-diag tcp OK' if socket.socket().connect_ex(('127.0.0.1',18769))==0 else 'LEG audio-diag tcp MISSING - tweak not injected or older deb in mediaserverd')\"; "
            "/var/jb/usr/bin/python3 -c \"import socket; print('LEG tel-sb tcp OK' if socket.socket().connect_ex(('127.0.0.1',18767))==0 else 'LEG tel-sb tcp MISSING - tap Respring or Userspace Reboot so SpringBoard loads 18767')\"; ",
            sr_doctor_script()];
        out = runShell(script, &ex);
        ok = [out containsString:@"LEG ctrl tcp OK"];
    } else if ([cmd isEqualToString:@"ensure_all"]) {
        // Auto-repair on app launch: only touch what is actually down.
        // Probes 18769 (read-only) — NEVER 18766!
        out = runShell(@"echo \"ensure uid=$(id -u)\"; "
            "launchctl print system/com.simrelay.bridge >/dev/null 2>&1 || launchctl bootstrap system /var/jb/Library/LaunchDaemons/com.simrelay.bridge.plist 2>&1; "
            "launchctl kickstart system/com.simrelay.bridge 2>&1; "
            // v0.5.16: 18769 listening is NOT healthy if hookMask=0 or
            // 18766/18768 unbound (old mediaserverd holding ports after
            // reboot). Restart mediaserverd only when no call is active.
            "if /var/jb/usr/bin/python3 -c \"import socket,json,sys; s=socket.socket(); s.settimeout(2); s.connect(('127.0.0.1',18769)); d=b''\n"
            "while b'\\n' not in d: d+=s.recv(65536)\n"
            "j=json.loads(d.splitlines()[0]); sys.exit(0 if (j.get('downFrames') or 0)>0 or (j.get('upFrames') or 0)>0 or (j.get('hookMask') and j.get('bind18766') and j.get('bind18768')) else 1)\" 2>/dev/null; then echo 'LEG audio hooks+binds OK'; "
            "else echo 'WARN audio hookMask/bind not ready - v0.5.23 retries hooks+binds automatically, NOT restarting mediaserverd (could drop a live normal call); end call then tap Repair if stuck >1min'; fi; "
            "if /var/jb/usr/bin/python3 -c \"import socket,sys; sys.exit(0 if all(socket.socket().connect_ex(('127.0.0.1',p))==0 for p in (18765,18767,18769)) else 1)\"; then echo 'LEG ctrl+audio-diag+tel OK - no restart needed'; "
            "else "
            "  if ! /var/jb/usr/bin/python3 -c \"import socket,sys; sys.exit(0 if all(socket.socket().connect_ex(('127.0.0.1',p))==0 for p in (18765,18769)) else 1)\"; then "
            "    echo 'LEG ctrl/audio missing - restarting callservicesd/mediaserverd'; killall -9 callservicesd mediaserverd 2>&1; "
            "    for i in $(seq 1 15); do sleep 1; /var/jb/usr/bin/python3 -c \"import socket,sys; sys.exit(0 if all(socket.socket().connect_ex(('127.0.0.1',p))==0 for p in (18765,18769)) else 1)\" && break; done; "
            "  fi; "
            "  if ! /var/jb/usr/bin/python3 -c \"import socket,sys; sys.exit(0 if socket.socket().connect_ex(('127.0.0.1',18767))==0 else 1)\"; then "
            "    echo 'WARN: SpringBoard 18767 missing - tap Respring or Userspace Reboot (not auto-resprung to avoid dropping live calls)'; "
            "  fi; "
            "fi; "
            "/var/jb/usr/bin/python3 -c \"import socket; [print('LEG',n,'tcp',p,'OK' if socket.socket().connect_ex(('127.0.0.1',p))==0 else 'MISSING') for n,p in [('ctrl',18765),('tel-sb',18767),('audio-diag',18769)]]\"", &ex);
        ok = [out containsString:@"LEG ctrl tcp 18765 OK"] || [out containsString:@"no restart needed"];
    } else if ([cmd isEqualToString:@"test_tone"]) {
        // Bridge polls this file and sends a 2s tone to paired XS.
        [@"tone" writeToFile:@"/var/jb/tmp/simrelay_test_tone" atomically:YES encoding:NSUTF8StringEncoding error:nil];
        out = @"Test tone sent to XS (2s, 880Hz). Hear it on XS = downlink OK.";
    } else if ([cmd isEqualToString:@"bypass_on"]) {
        // Kill switch: hook becomes pure pass-through, normal iPhone 7
        // calls fully restored, relay audio off until bypass_off.
        [@"bypass" writeToFile:@"/var/jb/tmp/simrelay_bypass" atomically:YES encoding:NSUTF8StringEncoding error:nil];
        chmod("/var/jb/tmp/simrelay_bypass", 0666);
        unlink("/var/jb/tmp/simrelay_relay_active");
        out = @"Normal calls ON: relay audio bypassed. Calls on this iPhone 7 work normally; XS relay voice is OFF until you tap Relay Audio ON.";
    } else if ([cmd isEqualToString:@"bypass_off"]) {
        unlink("/var/jb/tmp/simrelay_bypass");
        out = @"Relay audio ON: XS calls capture/inject again. Normal calls on this iPhone 7 stay untouched (bypass is automatic when XS does not own the call).";
    } else if ([cmd isEqualToString:@"diag_on"] || [cmd isEqualToString:@"diag_off"] ||
               [cmd isEqualToString:@"diag_tone_on"] || [cmd isEqualToString:@"diag_tone_off"]) {
        BOOL tone = [cmd hasPrefix:@"diag_tone"];
        BOOL on = [cmd hasSuffix:@"_on"];
        NSString *path = tone ? @"/var/jb/tmp/simrelay_diag_tone" : @"/var/jb/tmp/simrelay_diag";
        if (on) { [@"1" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]; chmod(path.UTF8String, 0666); }
        else unlink(path.UTF8String);
        out = tone ? (on ? @"Diag tone ON: caller hears clean 880Hz instead of XS mic (needs Diag ON + relay call). Clean tone = inject OK."
                         : @"Diag tone OFF.")
                   : (on ? @"Diag ON: zero/inject OFF, per-unit dump in hook log, no IO callback, one feeder. Local iPhone 7 call untouched."
                         : @"Diag OFF: normal relay zero/inject restored.");
    } else if ([cmd isEqualToString:@"rotate_secret"]) {
        // Pairing secret leaked in an old log: mint a new one, restart bridge.
        out = runShell(@"/var/jb/usr/bin/python3 -c \"import json,secrets; p='/var/jb/etc/simrelay/gateway.json'; c=json.load(open(p)); c['secret']=secrets.token_hex(16); json.dump(c,open(p,'w'),indent=2); print('pairing secret rotated - re-pair XS with new QR/payload')\" 2>&1; "
            "launchctl kickstart -k system/com.simrelay.bridge 2>&1; sleep 2; tail -n 10 /var/jb/tmp/simrelay_bridge.log 2>&1", &ex);
        ok = [out containsString:@"secret rotated"];
    } else if ([cmd isEqualToString:@"userspace_reboot"]) {
        out = runShell(@"echo \"userspace reboot uid=$(id -u) - phone will respring, reopen app after\"; "
            "nohup sh -c 'sleep 2; launchctl reboot userspace' >/var/jb/tmp/simrelay_userspace.log 2>&1 & echo started", &ex);
        ok = YES;
    } else if ([cmd isEqualToString:@"install_repair"]) {
        NSString *deb = req[@"deb"], *bridge = req[@"bridge"],
                 *plist = req[@"plist"], *script = req[@"script"];
        if (!safePath(deb, @[@"com.simrelay.iphone7gateway.deb"]) ||
            !safePath(bridge, @[@"simrelay_bridge.py"]) ||
            !safePath(plist, @[@"com.simrelay.bridge.plist"]) ||
            !safePath(script, @[@"install-on-phone.sh"])) {
            return @{@"ok": @NO, @"output": @"helper refused: bundled file paths not recognised",
                     @"config": [NSNull null]};
        }
        NSString *s = [NSString stringWithFormat:
            @"mkdir -p /var/jb/tmp/simrelay-app && cp -f %@ %@ %@ %@ /var/jb/tmp/simrelay-app/ && "
             "chmod 755 /var/jb/tmp/simrelay-app/install-on-phone.sh && "
             "sh /var/jb/tmp/simrelay-app/install-on-phone.sh /var/jb/tmp/simrelay-app/com.simrelay.iphone7gateway.deb; "
             "echo \"[installer exit $?]\"",
            q(deb), q(bridge), q(plist), q(script)];
        out = runShell(s, &ex);
        ok = [out containsString:@"[installer exit 0]"];
    } else {
        return @{@"ok": @NO, @"output": [NSString stringWithFormat:@"unknown cmd %@", cmd ?: @""],
                 @"config": [NSNull null]};
    }
    NSMutableDictionary *r = [@{@"ok": @(ok), @"output": out ?: @"",
                                @"exit": @(ex)} mutableCopy];
    NSDictionary *c = readConfig();
    r[@"config"] = c ?: (id)[NSNull null];
    return r;
}
int main(void) {
    @autoreleasepool {
        mkdir("/var/jb/tmp", 0777);
        unlink(SOCK);
        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) { NSLog(@"helper socket: %s", strerror(errno)); return 1; }
        struct sockaddr_un addr; memset(&addr, 0, sizeof(addr));
        addr.sun_family = AF_UNIX;
        strncpy(addr.sun_path, SOCK, sizeof(addr.sun_path) - 1);
        if (bind(fd, (struct sockaddr *)&addr, sizeof(addr))) {
            NSLog(@"helper bind: %s", strerror(errno)); return 1;
        }
        chown(SOCK, 0, 501); chmod(SOCK, 0660);
        listen(fd, 4);
        NSLog(@"simrelay-helper listening uid=%d", getuid());
        for (;;) {
            int c = accept(fd, NULL, NULL);
            if (c < 0) { if (errno != EINTR) usleep(200000); continue; }
            uid_t peerUid = 9999; gid_t peerGid = 9999;
            getpeereid(c, &peerUid, &peerGid);
            NSMutableData *data = [NSMutableData data];
            char buf[8192]; ssize_t n;
            struct timeval tv = {10, 0};
            setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
            while ((n = read(c, buf, sizeof(buf))) > 0) {
                [data appendBytes:buf length:(NSUInteger)n];
                if (memchr(buf, '\n', (size_t)n)) break;
                if (data.length > 65536) break;
            }
            NSDictionary *resp;
            if (peerUid != 0 && peerUid != 501) {
                resp = @{@"ok": @NO, @"output": @"peer uid refused", @"config": [NSNull null]};
            } else {
                id req = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                resp = [req isKindOfClass:[NSDictionary class]] ? handle(req)
                    : @{@"ok": @NO, @"output": @"bad JSON", @"config": [NSNull null]};
            }
            NSData *out = [NSJSONSerialization dataWithJSONObject:resp options:0 error:nil];
            if (out) {
                NSMutableData *line = [out mutableCopy];
                [line appendBytes:"\n" length:1];
                const uint8_t *p = line.bytes; size_t left = line.length;
                while (left) { ssize_t w = write(c, p, left); if (w <= 0) break; p += w; left -= (size_t)w; }
            }
            close(c);
        }
    }
}
