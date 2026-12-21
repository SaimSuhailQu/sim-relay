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
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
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
        out = [NSString stringWithFormat:@"helper alive uid=%d pid=%d", getuid(), getpid()];
    } else if ([cmd isEqualToString:@"config"]) {
        NSDictionary *c = readConfig();
        return @{@"ok": @(c != nil), @"output": c ? @"config read by helper" :
                 @"gateway.json missing/unreadable even as root - bridge has not created it yet",
                 @"config": c ?: [NSNull null]};
    } else if ([cmd isEqualToString:@"status"] || [cmd isEqualToString:@"logs"]) {
        out = runShell(@"echo \"helper uid=$(id -u)\"; "
            "echo '== dpkg'; /var/jb/usr/bin/dpkg-query -W -f='${Package} ${Version} ${Status}\\n' com.simrelay.iphone7gateway 2>&1; "
            "echo '== ellekit'; ls -d /var/jb/Library/MobileSubstrate/DynamicLibraries 2>&1; ls /var/jb/usr/lib/libellekit.dylib /var/jb/Library/Frameworks/CydiaSubstrate.framework 2>&1; "
            "echo '== tweak files'; ls -la /var/jb/Library/MobileSubstrate/DynamicLibraries/SimRelayHook.* 2>&1; cat /var/jb/Library/MobileSubstrate/DynamicLibraries/SimRelayHook.plist 2>&1; echo; "
            "echo '== sockets'; ls -la /var/jb/tmp/simrelay_* 2>&1; "
            "echo '== hook log (injection proof)'; tail -n 40 /var/jb/tmp/simrelay_hook.log 2>&1; "
            "echo '== bridge launchctl'; launchctl print system/com.simrelay.bridge 2>&1 | head -n 25; "
            "echo '== helper launchctl'; launchctl print system/com.simrelay.helper 2>&1 | head -n 12; "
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
        ok = [out containsString:@"simrelay_ctrl.sock"];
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
