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
static NSDictionary *handle(NSDictionary *req) {
    NSString *cmd = req[@"cmd"];
    int ex = 0; NSString *out = @""; BOOL ok = YES;
    if ([cmd isEqualToString:@"ping"]) {
        out = [NSString stringWithFormat:@"helper alive uid=%d pid=%d helperVersion=2 cmds=ping,config,status,start_bridge,stop_bridge,restart_daemons,repair_all,ensure_all,install_repair,rotate_secret,userspace_reboot,bypass_on,bypass_off,diag_on,diag_off,diag_tone_on,diag_tone_off", getuid(), getpid()];
    } else if ([cmd isEqualToString:@"config"]) {
        NSDictionary *c = readConfig();
        return @{@"ok": @(c != nil), @"output": c ? @"config read by helper" :
                 @"gateway.json missing/unreadable even as root - bridge has not created it yet",
                 @"config": c ?: [NSNull null]};
    } else if ([cmd isEqualToString:@"status"] || [cmd isEqualToString:@"logs"]) {
        out = runShell(@"echo \"helper uid=$(id -u)\"; "
            // launchctl sections first so app diagnostics parse them
            // even when the long logs below are cut.
            "echo '== bridge launchctl'; launchctl print system/com.simrelay.bridge 2>&1 | head -n 25; "
            "echo '== helper launchctl'; launchctl print system/com.simrelay.helper 2>&1 | head -n 12; "
            "echo '== dpkg'; /var/jb/usr/bin/dpkg-query -W -f='${Package} ${Version} ${Status}\\n' com.simrelay.iphone7gateway 2>&1; "
            "echo '== audio gate'; ls -la /var/jb/tmp/simrelay_bypass /var/jb/tmp/simrelay_relay_active 2>&1; [ -f /var/jb/tmp/simrelay_bypass ] && echo 'GATE BYPASS kill-switch ON - normal calls, relay voice off' || echo 'GATE auto - bypass unless XS owns call'; "
            "echo '== sockets'; /var/jb/usr/bin/python3 -c \"import socket; [print('LEG',n,'tcp',p,'OK' if socket.socket().connect_ex(('127.0.0.1',p))==0 else 'MISSING') for n,p in [('ctrl',18765),('audio',18766),('tel',18767)]]\" 2>&1; ls -la /var/jb/tmp/simrelay_* /tmp/simrelay_* 2>&1; "
            "echo '== daemons ps'; ps -ax 2>/dev/null | grep -E 'callservicesd|mediaserverd|simrelay' | grep -v grep; "
            "echo '== ellekit'; ls -d /var/jb/Library/MobileSubstrate/DynamicLibraries 2>&1; ls /var/jb/usr/lib/libellekit.dylib /var/jb/Library/Frameworks/CydiaSubstrate.framework 2>&1; "
            "echo '== tweak files'; ls -la /var/jb/Library/MobileSubstrate/DynamicLibraries/SimRelayHook.* /var/jb/usr/lib/TweakInject/SimRelayHook.* 2>&1; plutil -p /var/jb/Library/MobileSubstrate/DynamicLibraries/SimRelayHook.plist 2>&1 || cat /var/jb/Library/MobileSubstrate/DynamicLibraries/SimRelayHook.plist 2>&1; echo; "
            "echo '== hook log'; tail -n 40 /var/jb/tmp/simrelay_hook.log /tmp/simrelay_hook.log 2>&1; "
            "echo '== postinst log'; tail -n 20 /var/jb/tmp/simrelay_postinst.log 2>&1; "
            "echo '== bridge log'; tail -n 60 /var/jb/tmp/simrelay_bridge.log 2>&1", &ex);
        ok = (ex == 0);
    } else if ([cmd isEqualToString:@"start_bridge"] || [cmd isEqualToString:@"restart_bridge"]) {
        out = runShell(@"launchctl bootstrap system /var/jb/Library/LaunchDaemons/com.simrelay.bridge.plist 2>&1; "
            "launchctl kickstart -k system/com.simrelay.bridge 2>&1; sleep 2; "
            "launchctl print system/com.simrelay.bridge 2>&1 | head -n 25; "
            "ls -la /var/jb/tmp/simrelay_* 2>&1; tail -n 20 /var/jb/tmp/simrelay_bridge.log 2>&1", &ex);
        ok = [out containsString:@"com.simrelay.bridge"];
    } else if ([cmd isEqualToString:@"stop_bridge"]) {
        out = runShell(@"launchctl bootout system/com.simrelay.bridge 2>&1; echo \"[bootout exit $?]\"; sleep 1; "
            "launchctl print system/com.simrelay.bridge 2>&1 | head -n 5", &ex);
        ok = YES;
    } else if ([cmd isEqualToString:@"restart_daemons"]) {
        out = runShell(@"killall -9 callservicesd mediaserverd 2>&1; sleep 3; "
            "ls -la /var/jb/tmp/simrelay_* 2>&1; tail -n 20 /var/jb/tmp/simrelay_hook.log 2>&1", &ex);
        ok = [out containsString:@"LEG ctrl tcp OK"] || [out containsString:@"simrelay_ctrl.sock"];
    } else if ([cmd isEqualToString:@"repair_all"]) {
        // One-tap repair: bootstrap/kickstart helper+bridge, restart target
        // daemons so ElleKit re-injects, then report exact legs.
        out = runShell(@"echo \"repair uid=$(id -u)\"; "
            "mkdir -p /var/jb/tmp /var/jb/etc/simrelay; "
            "echo '== tweak files (never symlink: MobileSubstrate dir IS TweakInject on Dopamine, ln -sf replaced dpkg-owned dylib with self-symlink = Sileo corrupt)'; ls -la /var/jb/Library/MobileSubstrate/DynamicLibraries/SimRelayHook.* 2>&1; "
            "[ -s /var/jb/Library/MobileSubstrate/DynamicLibraries/SimRelayHook.dylib ] || echo 'LEG tweak dylib MISSING/EMPTY - reinstall deb in Sileo, repair cannot fake it'; "
            "echo '== dpkg state'; /var/jb/usr/bin/dpkg-query -W -f='${Package} ${Version} ${Status}\\n' com.simrelay.iphone7gateway 2>&1; "
            "echo '== helper (never kickstart -k self: it killed repair mid-run)'; launchctl bootstrap system /var/jb/Library/LaunchDaemons/com.simrelay.helper.plist 2>&1; echo \"[bootstrap helper exit $? - already loaded is fine]\"; "
            "echo '== bootstrap bridge'; launchctl bootstrap system /var/jb/Library/LaunchDaemons/com.simrelay.bridge.plist 2>&1; echo \"[bootstrap bridge exit $?]\"; "
            "launchctl kickstart -k system/com.simrelay.bridge 2>&1; echo \"[kickstart bridge exit $?]\" ; "
            "echo '== restart callservicesd/mediaserverd'; killall -9 callservicesd mediaserverd 2>&1; echo \"[killall exit $?]\" ; for i in $(seq 1 30); do sleep 1; /var/jb/usr/bin/python3 -c \"import socket,sys; sys.exit(0 if all(socket.socket().connect_ex(('127.0.0.1',p))==0 for p in (18765,18766)) else 1)\" && break; done; "
            "echo '== sockets after repair'; ls -la /var/jb/tmp/simrelay_* /tmp/simrelay_* 2>&1; "
            "echo '== hook log'; tail -n 40 /var/jb/tmp/simrelay_hook.log /tmp/simrelay_hook.log 2>&1; echo '== postinst log'; tail -n 20 /var/jb/tmp/simrelay_postinst.log 2>&1; "
            "echo '== verdict'; "
            " /var/jb/usr/bin/python3 -c \"import socket; print('LEG ctrl tcp OK' if socket.socket().connect_ex(('127.0.0.1',18765))==0 else 'LEG ctrl tcp MISSING - tweak not injected into callservicesd')\"; "
            " /var/jb/usr/bin/python3 -c \"import socket; print('LEG audio tcp OK' if socket.socket().connect_ex(('127.0.0.1',18766))==0 else 'LEG audio tcp MISSING - tweak not injected into mediaserverd')\"; "
            "[ -f /var/jb/tmp/simrelay_hook.log ] && echo 'LEG hook log present - injection happened, read lines above' || echo 'LEG hook log MISSING - dylib never loaded in any filtered process (filter/ElleKit/blacklist leg)'", &ex);
        ok = [out containsString:@"LEG ctrl tcp OK"];
    } else if ([cmd isEqualToString:@"ensure_all"]) {
        // Auto-repair on app launch: only touch what is actually down.
        out = runShell(@"echo \"ensure uid=$(id -u)\"; "
            "launchctl print system/com.simrelay.bridge >/dev/null 2>&1 || launchctl bootstrap system /var/jb/Library/LaunchDaemons/com.simrelay.bridge.plist 2>&1; "
            "launchctl kickstart system/com.simrelay.bridge 2>&1; "
            "if /var/jb/usr/bin/python3 -c \"import socket,sys; sys.exit(0 if all(socket.socket().connect_ex(('127.0.0.1',p))==0 for p in (18765,18766,18767)) else 1)\"; then echo 'LEG ctrl+audio+tel OK - no restart needed'; "
            "else echo 'LEG socket missing - restarting callservicesd/mediaserverd/SpringBoard hooks'; killall -9 callservicesd mediaserverd 2>&1; "
            "for i in $(seq 1 15); do sleep 1; /var/jb/usr/bin/python3 -c \"import socket,sys; sys.exit(0 if all(socket.socket().connect_ex(('127.0.0.1',p))==0 for p in (18765,18766)) else 1)\" && break; done; fi; "
            "/var/jb/usr/bin/python3 -c \"import socket; [print('LEG',n,'tcp',p,'OK' if socket.socket().connect_ex(('127.0.0.1',p))==0 else 'MISSING') for n,p in [('ctrl',18765),('audio',18766),('tel',18767)]]\"", &ex);
        ok = [out containsString:@"LEG ctrl tcp OK"] || [out containsString:@"no restart needed"];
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
