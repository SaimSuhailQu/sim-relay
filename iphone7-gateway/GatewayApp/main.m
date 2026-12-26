// main.m — SIM Relay iPhone 7 Gateway control app (TrollStore IPA).
//
// Single-file Objective-C / UIKit app for a jailbroken iPhone 7 on iOS 15
// (rootless Dopamine, /var/jb). It installs/repairs the gateway from files
// bundled in the .app (gateway/*.deb, simrelay_bridge.py,
// com.simrelay.bridge.plist, install-on-phone.sh — copied in by CI),
// starts/stops the bridge LaunchDaemon, shows status + pairing QR, and can
// ping / dial-test the tweak control socket directly.
//
// Root work runs through posix_spawn with a persona override (persona 99,
// uid/gid 0), the standard TrollStore route. If that does not yield uid 0
// the app says so plainly and does not pretend the action worked.
//
// NOT device-proven yet: built by CI, needs a real iPhone 7 test.

#import <UIKit/UIKit.h>
// QR is manually drawn (pure C encoder below): CoreImage QR crashed iPhone 7.
#include <spawn.h>
#include <sys/wait.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/select.h>
#include <signal.h>
#include <unistd.h>
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <stdlib.h>
#include <ifaddrs.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <net/if.h>

extern char **environ;

// Private persona spawn API (declared manually; not in the public SDK).
int posix_spawnattr_set_persona_np(posix_spawnattr_t *attr, uid_t persona_id, uint32_t flags);
int posix_spawnattr_set_persona_uid_np(posix_spawnattr_t *attr, uid_t uid);
int posix_spawnattr_set_persona_gid_np(posix_spawnattr_t *attr, gid_t gid);
#ifndef POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE
#define POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE 1
#endif

static NSString *const kJB = @"/var/jb";
static NSString *const kCtrlSock = @"tcp:18765";
static NSString *const kSpringBoardSock = @"tcp:18767";
static NSString *const kAudioDiagSock = @"tcp:18769";
static NSString *const kConfigPath = @"/var/jb/etc/simrelay/gateway.json";
static NSString *const kBridgeLog = @"/var/jb/tmp/simrelay_bridge.log";
static NSString *const kBridgeOutLog = @"/var/jb/tmp/simrelay_bridge.out.log";
static NSString *const kTweakPackage = @"com.simrelay.iphone7gateway";
static NSString *const kHelperSock = @"/var/jb/tmp/simrelay_helper.sock";
static NSString *const kDebURL = @"https://github.com/SaimSuhailQu/sim-relay/releases/download/iphone7-gateway-v0.5.27/com.simrelay.iphone7gateway_0.7.17_iphoneos-arm64.deb";
static NSString *const kAppVersion = @"0.5.27";

// ---------------------------------------------------------------------------
// Breadcrumb / crash log (readable next launch, shown in Logs)
// ---------------------------------------------------------------------------
static NSString *SRBreadcrumbPath(void) {
    NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *base = dirs.firstObject ?: NSTemporaryDirectory();
    return [base stringByAppendingPathComponent:@"simrelay-gateway-breadcrumb.log"];
}
static void SRBreadcrumb(NSString *msg) {
    @try {
        NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], msg ?: @""];
        for (NSString *path in @[SRBreadcrumbPath(), @"/var/jb/tmp/simrelay_gateway_app.log"]) {
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
            if (!fh) { [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
                       fh = [NSFileHandle fileHandleForWritingAtPath:path]; }
            if (fh) { [fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; }
        }
    } @catch (NSException *e) {}
}
static NSString *SRReadBreadcrumbs(void) {
    @try {
        NSString *t = [NSString stringWithContentsOfFile:SRBreadcrumbPath() encoding:NSUTF8StringEncoding error:nil];
        if (!t.length) t = [NSString stringWithContentsOfFile:@"/var/jb/tmp/simrelay_gateway_app.log" encoding:NSUTF8StringEncoding error:nil];
        if (t.length > 6000) t = [t substringFromIndex:t.length - 6000];
        return t.length ? t : @"(no breadcrumb log yet)";
    } @catch (NSException *e) { return @"(breadcrumb log unreadable)"; }
}
static void SRUncaught(NSException *e) {
    SRBreadcrumb([NSString stringWithFormat:@"UNCAUGHT %@: %@ stack=%@", e.name, e.reason, e.callStackSymbols]);
}

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

static NSString *SRShellQuote(NSString *s) {
    return [NSString stringWithFormat:@"'%@'",
            [s stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]];
}

static BOOL SRPathExists(NSString *path, BOOL *isDir, BOOL *isSocket) {
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) != 0) return NO;
    if (isDir) *isDir = S_ISDIR(st.st_mode);
    if (isSocket) *isSocket = S_ISSOCK(st.st_mode);
    return YES;
}

static NSString *SRAgeString(NSString *path) {
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) != 0) return @"missing";
    NSTimeInterval age = [[NSDate date] timeIntervalSince1970] - (NSTimeInterval)st.st_mtime;
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    NSString *when = [fmt stringFromDate:[NSDate dateWithTimeIntervalSince1970:st.st_mtime]];
    NSString *ageText;
    if (age < 0) ageText = @"in the future (clock?)";
    else if (age < 90) ageText = [NSString stringWithFormat:@"%.0fs ago", age];
    else if (age < 5400) ageText = [NSString stringWithFormat:@"%.0f min ago", age / 60.0];
    else if (age < 172800) ageText = [NSString stringWithFormat:@"%.1f h ago", age / 3600.0];
    else ageText = [NSString stringWithFormat:@"%.1f days ago", age / 86400.0];
    return [NSString stringWithFormat:@"%@ (%@, %lld bytes)", when, ageText, (long long)st.st_size];
}

static NSString *SRStripRootCheck(NSString *output) {
    if (!output) return @"";
    NSRange nl = [output rangeOfString:@"\n"];
    if ([output hasPrefix:@"[root-check"] && nl.location != NSNotFound) {
        return [output substringFromIndex:nl.location + 1];
    }
    return output;
}

// en0 (Wi-Fi) IPv4 address, falling back to any non-loopback IPv4.
static NSString *SRLocalIP(void) {
    struct ifaddrs *ifaddr = NULL;
    if (getifaddrs(&ifaddr) != 0) return nil;
    NSString *fallback = nil;
    NSString *en0 = nil;
    for (struct ifaddrs *p = ifaddr; p; p = p->ifa_next) {
        if (!p->ifa_addr || p->ifa_addr->sa_family != AF_INET) continue;
        if (p->ifa_flags & IFF_LOOPBACK) continue;
        char buf[INET_ADDRSTRLEN] = {0};
        struct sockaddr_in *sin = (struct sockaddr_in *)p->ifa_addr;
        if (!inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf))) continue;
        NSString *ip = [NSString stringWithUTF8String:buf];
        NSString *name = [NSString stringWithUTF8String:p->ifa_name ?: ""];
        if ([name isEqualToString:@"en0"]) { en0 = ip; break; }
        if (!fallback) fallback = ip;
    }
    freeifaddrs(ifaddr);
    return en0 ?: fallback;
}


// ---------------------------------------------------------------------------
// Process spawn with capture (persona root override + plain fallback)
// ---------------------------------------------------------------------------

// Returns @{output, exit, spawnError, personaUsed, timedOut, signal}
static NSDictionary *SRSpawnCapture(NSString *exe, NSArray<NSString *> *args,
                                    BOOL usePersona, NSTimeInterval timeout) {
    // Only ever called from an explicit user tap (Repair/Install/etc.),
    // never from launch or Refresh (v0.3.0 launch crash).
    SRBreadcrumb([NSString stringWithFormat:@"spawn exe=%@ persona=%d timeout=%.0f", exe, usePersona, timeout]);
    if (!exe.length || access(exe.fileSystemRepresentation, X_OK) != 0) {
        return @{@"output": [NSString stringWithFormat:@"[spawn skipped: %@ not executable]", exe ?: @"(nil)"],
                 @"exit": @-1, @"spawnError": @(ENOENT), @"personaUsed": @NO,
                 @"timedOut": @NO, @"signal": @0};
    }
    if (timeout <= 0 || timeout > 300) timeout = 20;
    NSMutableString *notes = [NSMutableString string];
    for (int attempt = 0; attempt < (usePersona ? 2 : 1); attempt++) {
        BOOL persona = usePersona && attempt == 0;
        int pipefd[2];
        if (pipe(pipefd) != 0) {
            return @{@"output": [NSString stringWithFormat:@"pipe() failed: %s", strerror(errno)],
                     @"exit": @-1, @"spawnError": @(errno), @"personaUsed": @NO,
                     @"timedOut": @NO, @"signal": @0};
        }
        // argv
        NSUInteger argc = args.count + 1;
        char **argv = calloc(argc + 1, sizeof(char *));
        argv[0] = strdup(exe.fileSystemRepresentation);
        for (NSUInteger i = 0; i < args.count; i++) argv[i + 1] = strdup(args[i].UTF8String);
        // env: inherit, but force a jailbreak-aware PATH and root HOME.
        NSMutableArray<NSString *> *envList = [NSMutableArray array];
        for (char **e = environ; e && *e; e++) {
            NSString *kv = [NSString stringWithUTF8String:*e];
            if ([kv hasPrefix:@"PATH="] || [kv hasPrefix:@"HOME="]) continue;
            [envList addObject:kv];
        }
        [envList addObject:@"PATH=/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin"];
        [envList addObject:@"HOME=/var/root"];
        char **envp = calloc(envList.count + 1, sizeof(char *));
        for (NSUInteger i = 0; i < envList.count; i++) envp[i] = strdup(envList[i].UTF8String);

        posix_spawn_file_actions_t actions;
        posix_spawn_file_actions_init(&actions);
        posix_spawn_file_actions_adddup2(&actions, pipefd[1], STDOUT_FILENO);
        posix_spawn_file_actions_adddup2(&actions, pipefd[1], STDERR_FILENO);
        posix_spawn_file_actions_addclose(&actions, pipefd[0]);
        posix_spawn_file_actions_addclose(&actions, pipefd[1]);

        posix_spawnattr_t attr;
        posix_spawnattr_init(&attr);
        if (persona) {
            posix_spawnattr_set_persona_np(&attr, 99, POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE);
            posix_spawnattr_set_persona_uid_np(&attr, 0);
            posix_spawnattr_set_persona_gid_np(&attr, 0);
        }
        pid_t pid = 0;
        int rc = posix_spawn(&pid, exe.fileSystemRepresentation, &actions, &attr, argv, envp);
        posix_spawnattr_destroy(&attr);
        posix_spawn_file_actions_destroy(&actions);
        for (NSUInteger i = 0; i < argc; i++) free(argv[i]);
        free(argv);
        for (NSUInteger i = 0; i < envList.count; i++) free(envp[i]);
        free(envp);
        close(pipefd[1]);

        if (rc != 0) {
            close(pipefd[0]);
            [notes appendFormat:@"[spawn %@ failed: %s (%d)]\n",
             persona ? @"with persona override" : @"plain", strerror(rc), rc];
            if (persona) continue; // fall back to a plain spawn
            return @{@"output": notes, @"exit": @-1, @"spawnError": @(rc),
                     @"personaUsed": @NO, @"timedOut": @NO, @"signal": @0};
        }

        NSMutableData *data = [NSMutableData data];
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
        NSDate *childExitedAt = nil;
        int status = 0;
        BOOL reaped = NO, timedOut = NO, eof = NO;
        while (!eof) {
            if (!reaped) {
                pid_t w = waitpid(pid, &status, WNOHANG);
                if (w == pid) { reaped = YES; childExitedAt = [NSDate date]; }
            }
            NSTimeInterval remain = [deadline timeIntervalSinceNow];
            if (remain <= 0) { timedOut = YES; break; }
            // Child done but a grandchild holds the pipe: drain briefly, stop.
            if (reaped && [childExitedAt timeIntervalSinceNow] < -1.0) break;
            fd_set rfds;
            FD_ZERO(&rfds);
            FD_SET(pipefd[0], &rfds);
            struct timeval tv = {0, 200000};
            int sel = select(pipefd[0] + 1, &rfds, NULL, NULL, &tv);
            if (sel > 0 && FD_ISSET(pipefd[0], &rfds)) {
                char buf[8192];
                ssize_t n = read(pipefd[0], buf, sizeof(buf));
                if (n > 0) [data appendBytes:buf length:(NSUInteger)n];
                else if (n == 0) eof = YES;
                else if (errno != EINTR && errno != EAGAIN) eof = YES;
            } else if (sel < 0 && errno != EINTR) {
                break;
            }
        }
        if (timedOut && !reaped) {
            kill(pid, SIGTERM);
            NSDate *grace = [NSDate dateWithTimeIntervalSinceNow:2];
            while (!reaped && [grace timeIntervalSinceNow] > 0) {
                if (waitpid(pid, &status, WNOHANG) == pid) reaped = YES;
                else usleep(100000);
            }
            if (!reaped) kill(pid, SIGKILL);
        }
        close(pipefd[0]);
        if (!reaped) {
            while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
        }
        int exitCode = -1, sig = 0;
        if (WIFEXITED(status)) exitCode = WEXITSTATUS(status);
        else if (WIFSIGNALED(status)) { sig = WTERMSIG(status); exitCode = 128 + sig; }
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
            ?: [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding] ?: @"";
        NSMutableString *out = [NSMutableString stringWithString:notes];
        [out appendString:text];
        if (timedOut) [out appendFormat:@"\n[app] Timed out after %.0fs; child killed.\n", timeout];
        if (sig) [out appendFormat:@"\n[app] Child killed by signal %d.\n", sig];
        return @{@"output": out, @"exit": @(exitCode), @"spawnError": @0,
                 @"personaUsed": @(persona), @"timedOut": @(timedOut), @"signal": @(sig)};
    }
    return @{@"output": notes, @"exit": @-1, @"spawnError": @-1,
             @"personaUsed": @NO, @"timedOut": @NO, @"signal": @0};
}

static NSString *SRFindShell(void) {
    for (NSString *p in @[@"/var/jb/bin/sh", @"/var/jb/usr/bin/sh", @"/bin/sh", @"/usr/bin/sh"]) {
        if (access(p.fileSystemRepresentation, X_OK) == 0) return p;
    }
    return nil;
}

// Run a shell script as root. The wrapper proves uid 0 before the real
// script runs, so a denied persona never half-runs an install as mobile.
static NSDictionary *SRRunRootShell(NSString *script, NSTimeInterval timeout) {
    NSString *sh = SRFindShell();
    if (!sh) {
        return @{@"output": @"ERROR: no shell found (/var/jb/bin/sh, /var/jb/usr/bin/sh, /bin/sh, /usr/bin/sh). "
                             @"Is the phone jailbroken (Dopamine) with the bootstrap installed?",
                 @"exit": @-1, @"spawnError": @0, @"personaUsed": @NO,
                 @"timedOut": @NO, @"signal": @0};
    }
    NSString *wrapped = [NSString stringWithFormat:
        @"export PATH=/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin; "
         "echo \"[root-check uid=$(id -u 2>/dev/null) gid=$(id -g 2>/dev/null) shell=%@]\"; "
         "if [ \"$(id -u 2>/dev/null)\" != \"0\" ]; then "
         "echo 'ERROR: root denied - persona spawn did not give uid 0. "
         "This app must be installed with TrollStore (platform entitlements) "
         "on the jailbroken phone; a normally-signed install cannot do this.'; "
         "exit 97; fi; %@",
        sh, script];
    return SRSpawnCapture(sh, @[@"-c", wrapped], YES, timeout);
}

// ---------------------------------------------------------------------------
// Tweak control socket client (ping / dial test)
// ---------------------------------------------------------------------------

// Connects, sends one JSON line, collects reply lines until the stop block
// returns YES or the deadline passes. Returns
// @{connected, error, lines: [NSString]}.
static NSDictionary *SRSocketExchange(NSString *path, NSString *jsonLine,
                                      NSTimeInterval seconds,
                                      BOOL (^stop)(NSDictionary *json, NSString *line)) {
    if (seconds <= 0 || seconds > 300) seconds = 5; // install_repair needs minutes, not 5s
    SRBreadcrumb([NSString stringWithFormat:@"socket exchange %@ timeout=%.0fs", path, seconds]);
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    BOOL isTCP = [path hasPrefix:@"tcp:"];
    int fd = socket(isTCP ? AF_INET : AF_UNIX, SOCK_STREAM, 0);
#ifdef SO_NOSIGPIPE
    if (fd >= 0) { int one = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one)); }
#endif
    if (fd < 0) {
        return @{@"connected": @NO, @"lines": lines,
                 @"error": [NSString stringWithFormat:@"socket() failed: %s", strerror(errno)]};
    }
    struct sockaddr_un addr;
    struct sockaddr_in taddr;
    memset(&addr, 0, sizeof(addr)); memset(&taddr, 0, sizeof(taddr));
    addr.sun_family = AF_UNIX;
    if (!isTCP && path.length >= sizeof(addr.sun_path)) {
        close(fd);
        return @{@"connected": @NO, @"lines": lines, @"error": @"socket path too long"};
    }
    if (!isTCP) strncpy(addr.sun_path, path.fileSystemRepresentation, sizeof(addr.sun_path) - 1);
    taddr.sin_family = AF_INET;
    taddr.sin_port = htons((uint16_t)[[path substringFromIndex:4] intValue]);
    taddr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    // Non-blocking connect with a short deadline, then select-driven reads.
    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    int rc = isTCP ? connect(fd, (struct sockaddr *)&taddr, sizeof(taddr)) : connect(fd, (struct sockaddr *)&addr, sizeof(addr));
    if (rc != 0 && errno != EINPROGRESS) {
        NSString *err = [NSString stringWithFormat:@"connect(%@) failed: %s (%d)",
                         path, strerror(errno), errno];
        close(fd);
        return @{@"connected": @NO, @"lines": lines, @"error": err};
    }
    if (rc != 0) {
        fd_set wfds;
        FD_ZERO(&wfds);
        FD_SET(fd, &wfds);
        struct timeval tv = {3, 0};
        if (select(fd + 1, NULL, &wfds, NULL, &tv) <= 0) {
            close(fd);
            return @{@"connected": @NO, @"lines": lines,
                     @"error": @"connect timed out after 3s"};
        }
        int soErr = 0;
        socklen_t len = sizeof(soErr);
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len);
        if (soErr != 0) {
            close(fd);
            return @{@"connected": @NO, @"lines": lines,
                     @"error": [NSString stringWithFormat:@"connect(%@) failed: %s (%d)",
                                path, strerror(soErr), soErr]};
        }
    }
    fcntl(fd, F_SETFL, flags);
    if (!jsonLine.length) { close(fd); return @{@"connected": @YES, @"lines": lines, @"error": @""}; }
    NSString *wire = [jsonLine stringByAppendingString:@"\n"];
    const char *bytes = wire.UTF8String;
    size_t left = strlen(bytes);
    while (left > 0) {
        ssize_t n = send(fd, bytes, left, 0);
        if (n <= 0) {
            NSString *err = [NSString stringWithFormat:@"send failed: %s", strerror(errno)];
            close(fd);
            return @{@"connected": @YES, @"lines": lines, @"error": err};
        }
        bytes += n;
        left -= (size_t)n;
    }
    NSMutableData *pending = [NSMutableData data];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
    BOOL done = NO;
    while (!done) {
        NSTimeInterval remain = [deadline timeIntervalSinceNow];
        if (remain <= 0) break;
        fd_set rfds;
        FD_ZERO(&rfds);
        FD_SET(fd, &rfds);
        struct timeval tv;
        tv.tv_sec = (time_t)remain;
        tv.tv_usec = (suseconds_t)((remain - tv.tv_sec) * 1000000);
        int sel = select(fd + 1, &rfds, NULL, NULL, &tv);
        if (sel <= 0) break;
        char buf[4096];
        ssize_t n = recv(fd, buf, sizeof(buf), 0);
        if (n <= 0) break; // EOF: tweak dropped us (bridge may have reconnected)
        [pending appendBytes:buf length:(NSUInteger)n];
        for (;;) {
            const char *b = pending.bytes;
            NSUInteger plen = pending.length;
            const char *nl = memchr(b, '\n', plen);
            if (!nl) break;
            NSUInteger lineLen = (NSUInteger)(nl - b);
            NSData *lineData = [pending subdataWithRange:NSMakeRange(0, lineLen)];
            [pending replaceBytesInRange:NSMakeRange(0, lineLen + 1) withBytes:NULL length:0];
            NSString *line = [[NSString alloc] initWithData:lineData
                                                   encoding:NSUTF8StringEncoding] ?: @"";
            line = [line stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (!line.length) continue;
            [lines addObject:line];
            NSDictionary *json = nil;
            id parsed = [NSJSONSerialization JSONObjectWithData:lineData options:0 error:nil];
            if ([parsed isKindOfClass:[NSDictionary class]]) json = parsed;
            if (stop && stop(json, line)) { done = YES; break; }
        }
        if (pending.length > 1048576) [pending setLength:0]; // helper status line can be large
    }
    close(fd);
    return @{@"connected": @YES, @"lines": lines, @"error": @""};
}

static NSDictionary *SRJSONOfLine(NSString *line) {
    id parsed = [NSJSONSerialization JSONObjectWithData:
                 [line dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    return [parsed isKindOfClass:[NSDictionary class]] ? parsed : nil;
}

// ---------------------------------------------------------------------------
// UI — Noir Graphite
// ---------------------------------------------------------------------------

static UIColor *SRColor(uint32_t rgb) {
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                           green:((rgb >> 8) & 0xFF) / 255.0
                            blue:(rgb & 0xFF) / 255.0 alpha:1.0];
}
static UIColor *kBG(void)      { return SRColor(0x0B0C0E); }
static UIColor *kCard(void)    { return SRColor(0x17191F); }
static UIColor *kBorder(void)  { return SRColor(0x2A2D36); }
static UIColor *kText(void)    { return SRColor(0xF2F3F5); }
static UIColor *kMuted(void)   { return SRColor(0x9AA0AE); }
static UIColor *kAccent(void)  { return SRColor(0x8FB8FF); }
static UIColor *kGood(void)    { return SRColor(0x4ADE80); }
static UIColor *kWarn(void)    { return SRColor(0xFACC15); }
static UIColor *kBad(void)     { return SRColor(0xF87171); }


// Root helper daemon client. Persona spawn is denied on device
// (2026-12-22 screenshot: Operation not permitted, uid 501), so root work
// goes to simrelay-helper (LaunchDaemon in the .deb, uid 0).
// Dial/Ping retry: right after Repair/install, callservicesd may restart
// briefly; retry connect for up to 10s without appearing frozen.
static NSDictionary *SRSocketExchangeRetry(NSString *path, NSString *jsonLine,
                                      NSTimeInterval seconds,
                                      BOOL (^stop)(NSDictionary *json, NSString *line)) {
    NSDictionary *r = nil;
    for (int i = 0; i < 10; i++) {
        r = SRSocketExchange(path, jsonLine, seconds, stop);
        if ([r[@"connected"] boolValue]) return r;
        sleep(1);
    }
    return r;
}

static NSDictionary *SRHelperRequest(NSDictionary *req, NSTimeInterval seconds) {
    if (access(kHelperSock.fileSystemRepresentation, F_OK) != 0) {
        SRBreadcrumb(@"helper request skipped: socket file missing");
        return nil;
    }
    SRBreadcrumb([NSString stringWithFormat:@"helper request cmd=%@", req[@"cmd"]]);
    NSData *json = [NSJSONSerialization dataWithJSONObject:req options:0 error:nil];
    if (!json) return nil;
    NSString *line = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
    __block NSDictionary *resp = nil;
    NSDictionary *r = SRSocketExchange(kHelperSock, line, seconds,
        ^BOOL(NSDictionary *j, NSString *l) {
            if (j[@"ok"] != nil) { resp = j; return YES; }
            return NO;
        });
    if (![r[@"connected"] boolValue] || !resp) return nil;
    return resp;
}
static NSString *SRHelperMissingText(void) {
    return [NSString stringWithFormat:
        @"The gateway helper is not running yet. Next step: tap Repair Helper + Sockets. "
         "If it still says this, do the one-time install below (no laptop needed).\n\n"
         "ONE-TIME, no laptop: install the new .deb once - it contains the "
         "helper daemon + fixed tweak filter.\n"
         "1. Download in Safari on iPhone 7:\n%@\n"
         "2. Open it with Filza (or Sileo) -> Install. ElleKit + Python 3 "
         "must be in Sileo first.\n"
         "3. Userspace reboot / re-jailbreak in Dopamine if asked.\n"
         "4. Reopen this app -> Refresh. Helper row must say alive; after "
         "that Install/Repair, Start/Stop, config and logs all work from "
         "this app with no terminal.\n\n"
         "Persona-spawn root was proven denied on this phone, so the app "
         "no longer pretends that route works.", kHelperSock, kDebURL];
}
// Return one "== header" section of helper status output, without the
// header, up to the next "== " header line. Keeps multi-line launchctl
// output intact so the Bridge daemon row is never blank.
static NSString *SRHelperSection(NSString *out, NSString *header) {
    if (!out.length || !header.length) return @"";
    NSRange r = [out rangeOfString:header];
    if (r.location == NSNotFound) return @"";
    NSUInteger from = NSMaxRange(r);
    NSRange next = [out rangeOfString:@"\n== " options:0
                              range:NSMakeRange(from, out.length - from)];
    NSUInteger end = next.location == NSNotFound ? out.length : next.location;
    return [[out substringWithRange:NSMakeRange(from, end - from)]
            stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
}


// One-tap self-repair: revive helper without terminal. Tries, in order:
// ping, launchctl bootstrap/kickstart (plain + persona), spawn installed
// helper directly, spawn bundled helper, sudo -n. Each leg logged exactly.
static BOOL SRHelperAlive(void) {
    return SRHelperRequest(@{@"cmd": @"ping"}, 3) != nil;
}
static NSString *SRReviveHelper(NSString *bundledDir) {
    NSMutableString *log = [NSMutableString stringWithString:@"== app self-repair (no terminal) ==\n"];
    if (SRHelperAlive()) { [log appendString:@"LEG helper: already alive\n"]; return log; }
    [log appendString:@"LEG helper: not reachable, trying revive routes\n"];
    NSString *sh = SRFindShell() ?: @"/bin/sh";
    NSArray<NSString *> *scripts = @[
        @"sudo -n /var/jb/usr/libexec/simrelay-revive 2>&1; echo \"[sudo revive exit $?]\"",
        @"launchctl bootstrap system /var/jb/Library/LaunchDaemons/com.simrelay.helper.plist 2>&1; echo \"[bootstrap exit $?]\"; launchctl kickstart -k system/com.simrelay.helper 2>&1; echo \"[kickstart exit $?]\"",
        @"sudo -n launchctl bootstrap system /var/jb/Library/LaunchDaemons/com.simrelay.helper.plist 2>&1; echo \"[sudo bootstrap exit $?]\"; sudo -n launchctl kickstart -k system/com.simrelay.helper 2>&1; echo \"[sudo kickstart exit $?]\"",
    ];
    for (NSString *s in scripts) {
        for (NSNumber *persona in @[@NO, @YES]) {
            NSDictionary *r = SRSpawnCapture(sh, @[@"-c",
                [NSString stringWithFormat:@"export PATH=/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin; echo \"[uid=$(id -u)]\"; %@", s]],
                persona.boolValue, 20);
            [log appendFormat:@"-- launchctl %@:\n%@\n", persona.boolValue ? @"persona" : @"plain", r[@"output"] ?: @""];
            usleep(700000);
            if (SRHelperAlive()) { [log appendString:@"LEG helper: revived via launchctl\n"]; return log; }
        }
    }
    NSMutableArray<NSString *> *helpers = [NSMutableArray arrayWithObject:@"/var/jb/usr/libexec/simrelay-helper"];
    if (bundledDir) [helpers addObject:[bundledDir stringByAppendingPathComponent:@"simrelay-helper"]];
    for (NSString *h in helpers) {
        if (access(h.fileSystemRepresentation, X_OK) != 0) {
            [log appendFormat:@"-- helper binary %@ not executable/accessible\n", h]; continue;
        }
        for (NSNumber *persona in @[@YES, @NO]) {
            // Detached spawn: helper daemonises itself by staying in foreground;
            // spawn capture with short timeout would kill it, so use nohup shell.
            NSDictionary *r = SRSpawnCapture(sh, @[@"-c",
                [NSString stringWithFormat:@"nohup '%@' >/var/jb/tmp/simrelay_helper_app.log 2>&1 & echo \"[spawned pid $! uid=$(id -u)]\"",
                 [h stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]]],
                persona.boolValue, 10);
            [log appendFormat:@"-- spawn helper %@ %@:\n%@\n", h, persona.boolValue ? @"persona" : @"plain", r[@"output"] ?: @""];
            for (int i = 0; i < 10 && !SRHelperAlive(); i++) usleep(400000);
            if (SRHelperAlive()) {
                NSDictionary *ping = SRHelperRequest(@{@"cmd": @"ping"}, 3);
                [log appendFormat:@"LEG helper: revived by direct spawn (%@)\n", ping[@"output"] ?: @""];
                return log;
            }
        }
    }
    [log appendString:@"LEG helper: STILL DEAD after launchctl + direct spawn + sudo routes.\n"
        "Exact leg: app uid 501 cannot bootstrap system daemon and helper binary would not stay up. "
        "Use Userspace Reboot button in app, re-jailbreak in Dopamine if asked, reopen app - helper LaunchDaemon should load at jailbreak. "
        "If still dead, one-time .deb install via Filza/Sileo (link in STATUS) is the remaining route.\n"];
    return log;
}

// SRQR-BEGIN manually drawn QR encoder (byte mode, EC level M, mask 0,
// versions 1-10). Pure C, no CoreImage/GPU: CoreImage QR crashed this
// iPhone 7 (CIContext GLContext SIGSEGV, ips 2026-12-22).
static uint8_t srqr_exp[512], srqr_log[256];
static void srqr_gf_init(void){int x=1;for(int i=0;i<255;i++){srqr_exp[i]=(uint8_t)x;srqr_log[x]=(uint8_t)i;x<<=1;if(x&0x100)x^=0x11d;}for(int i=255;i<512;i++)srqr_exp[i]=srqr_exp[i-255];}
static uint8_t srqr_mul(uint8_t a,uint8_t b){return (a&&b)?srqr_exp[srqr_log[a]+srqr_log[b]]:0;}
static const int srqr_total[11]={0,26,44,70,100,134,172,196,242,292,346};
static const int srqr_ec[11]={0,10,16,26,18,24,16,18,22,22,26};
static const int srqr_blocks[11]={0,1,1,1,2,2,4,4,4,5,5};
static const int srqr_align[11][3]={{0,0,0},{0,0,0},{6,18,0},{6,22,0},{6,26,0},{6,30,0},{6,34,0},{6,22,38},{6,24,42},{6,26,46},{6,28,50}};
static int srqr_size; static uint8_t srqr_mod[57*57], srqr_fun[57*57];
static void srqr_set(int x,int y,int v){if(x>=0&&x<srqr_size&&y>=0&&y<srqr_size){srqr_mod[y*57+x]=(uint8_t)v;srqr_fun[y*57+x]=1;}}
static int srqr_getbit(int x,int i){return (x>>i)&1;}
static void srqr_draw_format(int mask){
    int data=mask;
    int rem=data;
    for(int i=0;i<10;i++) rem=(rem<<1)^(((rem>>9)&1)*0x537);
    int bits=((data<<10)|rem)^0x5412;
    for(int i=0;i<=5;i++) srqr_set(8,i,srqr_getbit(bits,i));
    srqr_set(8,7,srqr_getbit(bits,6));
    srqr_set(8,8,srqr_getbit(bits,7));
    srqr_set(7,8,srqr_getbit(bits,8));
    for(int i=9;i<15;i++) srqr_set(14-i,8,srqr_getbit(bits,i));
    for(int i=0;i<8;i++) srqr_set(srqr_size-1-i,8,srqr_getbit(bits,i));
    for(int i=8;i<15;i++) srqr_set(8,srqr_size-15+i,srqr_getbit(bits,i));
    srqr_set(8,srqr_size-8,1);
}
static void srqr_draw_function(int version){
    int n=srqr_size;
    for(int i=0;i<n;i++){ srqr_set(6,i,i%2==0); srqr_set(i,6,i%2==0); }
    const int corners[3][2]={{0,0},{n-7,0},{0,n-7}};
    for(int c=0;c<3;c++){
        int cx=corners[c][0], cy=corners[c][1];
        for(int dy=-1;dy<=7;dy++)for(int dx=-1;dx<=7;dx++){
            int v=(dx>=0&&dx<=6&&(dy==0||dy==6))||(dy>=0&&dy<=6&&(dx==0||dx==6))
                ||(dx>=2&&dx<=4&&dy>=2&&dy<=4);
            srqr_set(cx+dx,cy+dy,v);
        }
    }
    int na = version==1?0:(version<=6?2:3);
    for(int i=0;i<na;i++)for(int j=0;j<na;j++){
        int cx=srqr_align[version][i], cy=srqr_align[version][j];
        if((cx==6&&cy==6)||(cx==6&&cy==n-7)||(cx==n-7&&cy==6)) continue;
        for(int dy=-2;dy<=2;dy++)for(int dx=-2;dx<=2;dx++)
            srqr_set(cx+dx,cy+dy, dx==2||dx==-2||dy==2||dy==-2||(dx==0&&dy==0));
    }
    srqr_draw_format(0);
    if(version>=7){
        int rem=version;
        for(int i=0;i<12;i++) rem=(rem<<1)^(((rem>>11)&1)*0x1f25);
        int bits=(version<<12)|rem;
        for(int i=0;i<18;i++){
            int v=srqr_getbit(bits,i);
            srqr_set(n-11+i%3,i/3,v);
            srqr_set(i/3,n-11+i%3,v);
        }
    }
}
static int SRQREncode(const char *text, uint8_t *out){
    srqr_gf_init();
    int len=(int)strlen(text);
    int version=0, dataCW=0;
    for(int v=1;v<=10;v++){
        int dcw=srqr_total[v]-srqr_ec[v]*srqr_blocks[v];
        int headerBits=4+(v<=9?8:16);
        if(headerBits+len*8<=dcw*8){version=v;dataCW=dcw;break;}
    }
    if(!version) return 0;
    uint8_t data[216]; memset(data,0,sizeof(data));
    int bitpos=0;
    #define SRQR_PUT(val,bits) do{int srqrv=(val);for(int srqri=(bits)-1;srqri>=0;srqri--){if((srqrv>>srqri)&1)data[bitpos>>3]|=(uint8_t)(0x80>>(bitpos&7));bitpos++;}}while(0)
    SRQR_PUT(0x4,4);
    SRQR_PUT(len, version<=9?8:16);
    for(int i=0;i<len;i++) SRQR_PUT((uint8_t)text[i],8);
    int capBits=dataCW*8;
    int term=capBits-bitpos; if(term>4)term=4;
    bitpos+=term;
    while(bitpos%8) bitpos++;
    for(int pad=0;bitpos<capBits;pad^=1){ SRQR_PUT(pad?0x11:0xEC,8); }
    #undef SRQR_PUT
    int nb=srqr_blocks[version], ec=srqr_ec[version];
    int shortTotal=srqr_total[version]/nb;
    int longBlocks=srqr_total[version]%nb;
    int shortData=shortTotal-ec;
    uint8_t blocks[5][64]; int blockLen[5];
    uint8_t ecc[5][26];
    uint8_t divisor[26]; memset(divisor,0,sizeof(divisor)); divisor[ec-1]=1;
    int root=1;
    for(int i=0;i<ec;i++){
        for(int j=0;j<ec;j++){
            divisor[j]=srqr_mul(divisor[j],(uint8_t)root);
            if(j+1<ec) divisor[j]^=divisor[j+1];
        }
        root=srqr_mul((uint8_t)root,0x02);
    }
    int offset=0;
    for(int b=0;b<nb;b++){
        int blen=shortData+(b>=nb-longBlocks?1:0);
        blockLen[b]=blen;
        memcpy(blocks[b],data+offset,blen); offset+=blen;
        uint8_t rem[26]; memset(rem,0,sizeof(rem));
        for(int i=0;i<blen;i++){
            int factor=blocks[b][i]^rem[0];
            memmove(rem,rem+1,ec-1); rem[ec-1]=0;
            for(int j=0;j<ec;j++) rem[j]^=srqr_mul(divisor[j],(uint8_t)factor);
        }
        memcpy(ecc[b],rem,ec);
    }
    uint8_t result[346]; int rlen=0;
    int maxLen=shortData+1;
    for(int i=0;i<maxLen;i++)for(int b=0;b<nb;b++)
        if(i<blockLen[b]) result[rlen++]=blocks[b][i];
    for(int i=0;i<ec;i++)for(int b=0;b<nb;b++) result[rlen++]=ecc[b][i];
    srqr_size=version*4+17;
    memset(srqr_mod,0,sizeof(srqr_mod)); memset(srqr_fun,0,sizeof(srqr_fun));
    srqr_draw_function(version);
    int n=srqr_size, bitIdx=0, totalBits=rlen*8;
    for(int right=n-1;right>=1;right-=2){
        if(right==6) right=5;
        for(int vert=0;vert<n;vert++){
            for(int j=0;j<2;j++){
                int x=right-j;
                int upward=((right+1)&2)==0;
                int y=upward?n-1-vert:vert;
                if(!srqr_fun[y*57+x]){
                    int v=0;
                    if(bitIdx<totalBits) v=(result[bitIdx>>3]>>(7-(bitIdx&7)))&1;
                    bitIdx++;
                    if((x+y)%2==0) v^=1;
                    srqr_mod[y*57+x]=(uint8_t)v;
                }
            }
        }
    }
    srqr_draw_format(0);
    for(int y=0;y<n;y++)for(int x=0;x<n;x++) out[y*n+x]=srqr_mod[y*57+x];
    return n;
}
// SRQR-END


// Render QR modules into a UIImage with a plain bitmap context (no GPU).
static UIImage *SRQRImage(NSString *payload) {
    static uint8_t modules[57*57];
    int n = SRQREncode(payload.UTF8String ?: "", modules);
    if (n <= 0) return nil;
    int border = 4, scale = 8, dim = (n + border*2) * scale;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceGray();
    CGContextRef ctx = CGBitmapContextCreate(NULL, dim, dim, 8, dim, cs,
                                             (CGBitmapInfo)kCGImageAlphaNone);
    CGColorSpaceRelease(cs);
    if (!ctx) return nil;
    CGContextSetGrayFillColor(ctx, 1.0, 1.0);
    CGContextFillRect(ctx, CGRectMake(0, 0, dim, dim));
    CGContextSetGrayFillColor(ctx, 0.0, 1.0);
    for (int y = 0; y < n; y++) for (int x = 0; x < n; x++)
        if (modules[y*n+x])
            CGContextFillRect(ctx, CGRectMake((x+border)*scale,
                              dim-(y+border+1)*scale, scale, scale));
    CGImageRef img = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!img) return nil;
    UIImage *ui = [UIImage imageWithCGImage:img];
    CGImageRelease(img);
    return ui;
}

typedef NS_ENUM(NSInteger, SRState) { SRStateOK, SRStateWarn, SRStateBad, SRStateNeutral };

@interface GatewayViewController : UIViewController <UITextFieldDelegate>
@property (nonatomic, strong) UIStackView *stack;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UILabel *> *rowValues;
@property (nonatomic, strong) NSMutableArray<UIButton *> *actionButtons;
@property (nonatomic, strong) UILabel *busyLabel;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UITextField *numberField;
@property (nonatomic, strong) UITextView *logView;
@property (nonatomic, strong) UILabel *pairCodeLabel;
@property (nonatomic, strong) UILabel *pairHostLabel;
@property (nonatomic, strong) UILabel *pairRelayLabel;
@property (nonatomic, strong) UITextView *payloadView;
@property (nonatomic, strong) UIImageView *qrView;
@property (nonatomic, strong) UILabel *qrPlaceholder;
@property (nonatomic, copy) NSString *lastActionTitle;
@property (nonatomic, copy) NSString *lastActionOutput;
@property (nonatomic, copy) NSString *lastDoctorOutput;
@property (nonatomic, copy) NSString *bridgeLogTail;
@property (nonatomic, strong) UILabel *verdictLabel;
@property (nonatomic, strong) NSArray<NSDictionary *> *statusEntries;
@property (nonatomic, copy) NSString *pairingPayload;
@property (nonatomic, copy) NSString *pairingCode;
@property (nonatomic, copy) NSString *pairingHost;
@property (nonatomic, copy) NSString *pairingRelay;
@property (nonatomic) BOOL busy;
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIView *homeAnchor, *relayAnchor, *simsAnchor, *logsAnchor, *moreAnchor;
@property (nonatomic, strong) NSMutableArray<UIButton *> *navButtons;
@property (nonatomic, strong) NSArray<NSArray<UIView *> *> *pageViews;
@property (nonatomic, strong) UILabel *heroChip, *heroMeta, *heroTitle;
@property (nonatomic, strong) UILabel *heroCall, *heroClients, *heroPath;
@property (nonatomic, strong) UILabel *batteryBig, *batterySub, *signalBig, *signalSub, *signalBars;
@property (nonatomic, strong) UILabel *clientsBig, *clientsSub, *clientsDots, *audioBig, *audioSub;
@property (nonatomic, strong) UIProgressView *batteryBar;
@property (nonatomic, strong) UILabel *doctorSub, *chipSIM, *chipLink, *chipAudio, *activityLabel;
@end

@implementation GatewayViewController

- (UILabel *)label:(NSString *)text size:(CGFloat)size weight:(UIFontWeight)weight
             color:(UIColor *)color mono:(BOOL)mono {
    UILabel *l = [[UILabel alloc] init];
    l.text = text;
    l.font = mono ? [UIFont monospacedSystemFontOfSize:size weight:weight]
                  : [UIFont systemFontOfSize:size weight:weight];
    l.textColor = color;
    l.numberOfLines = 0;
    return l;
}

- (UIStackView *)cardWithTitle:(NSString *)title {
    UIView *card = [[UIView alloc] init];
    card.backgroundColor = kCard();
    card.layer.cornerRadius = 14;
    card.layer.borderWidth = 1;
    card.layer.borderColor = kBorder().CGColor;
    UIStackView *inner = [[UIStackView alloc] init];
    inner.axis = UILayoutConstraintAxisVertical;
    inner.spacing = 10;
    inner.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:inner];
    [NSLayoutConstraint activateConstraints:@[
        [inner.topAnchor constraintEqualToAnchor:card.topAnchor constant:14],
        [inner.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14],
        [inner.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [inner.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
    ]];
    if (title.length) {
        [inner addArrangedSubview:[self label:title size:13 weight:UIFontWeightBold
                                        color:kMuted() mono:NO]];
    }
    [self.stack addArrangedSubview:card];
    return inner;
}

- (UIButton *)button:(NSString *)title action:(SEL)action accent:(BOOL)accent {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:accent ? SRColor(0x0B0C0E) : kText() forState:UIControlStateNormal];
    [b setTitleColor:kMuted() forState:UIControlStateDisabled];
    b.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    b.titleLabel.numberOfLines = 2;
    b.titleLabel.textAlignment = NSTextAlignmentCenter;
    b.backgroundColor = accent ? kAccent() : SRColor(0x22252E);
    b.layer.cornerRadius = 10;
    b.layer.borderWidth = 1;
    b.layer.borderColor = accent ? kAccent().CGColor : kBorder().CGColor;
    b.contentEdgeInsets = UIEdgeInsetsMake(8, 8, 8, 8);
    [b.heightAnchor constraintGreaterThanOrEqualToConstant:48].active = YES;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [self.actionButtons addObject:b];
    return b;
}

- (UIStackView *)buttonRow:(NSArray<UIButton *> *)buttons {
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:buttons];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 10;
    row.distribution = UIStackViewDistributionFillEqually;
    return row;
}

- (void)addStatusRow:(UIStackView *)card key:(NSString *)key title:(NSString *)title {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisVertical;
    row.spacing = 2;
    [row addArrangedSubview:[self label:title size:12 weight:UIFontWeightSemibold
                                  color:kMuted() mono:NO]];
    UILabel *value = [self label:@"…" size:13 weight:UIFontWeightRegular
                           color:kText() mono:YES];
    [row addArrangedSubview:value];
    self.rowValues[key] = value;
    [card addArrangedSubview:row];
}

// ---------------------------------------------------------------------------
// Dashboard (identical composition to the Android gateway dashboard /
// design image): header, hero, overview 2x2 tiles, Doctor card, recent
// activity, floating pill nav. Live values only where the phone/bridge
// really provides them (UIDevice battery, SpringBoard signal/carrier,
// ctrl/audio diag JSON); honest placeholders elsewhere. No CoreImage.
// ---------------------------------------------------------------------------
static UIColor *kGreen(void)     { return SRColor(0x4ADE80); }
static UIColor *kGreenBright(void){ return SRColor(0x8CF5A6); }
static UIColor *kDashCard(void)  { return SRColor(0x12141A); }
static UIColor *kDashBorder(void){ return SRColor(0x262A35); }

- (UIImageView *)dashIcon:(NSString *)name size:(CGFloat)size color:(UIColor *)color {
    UIImageView *iv = [[UIImageView alloc] initWithImage:
        [[UIImage systemImageNamed:name] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
    iv.tintColor = color;
    iv.contentMode = UIViewContentModeScaleAspectFit;
    [iv.widthAnchor constraintEqualToConstant:size].active = YES;
    [iv.heightAnchor constraintEqualToConstant:size].active = YES;
    return iv;
}
- (UIView *)dashIconBox:(NSString *)name size:(CGFloat)box icon:(CGFloat)icon
                     bg:(UIColor *)bg border:(UIColor *)border color:(UIColor *)color {
    UIView *v = [[UIView alloc] init];
    v.backgroundColor = bg;
    v.layer.cornerRadius = box * 0.3;
    v.layer.borderWidth = 1;
    v.layer.borderColor = border.CGColor;
    [v.widthAnchor constraintEqualToConstant:box].active = YES;
    [v.heightAnchor constraintEqualToConstant:box].active = YES;
    UIImageView *iv = [self dashIcon:name size:icon color:color];
    iv.translatesAutoresizingMaskIntoConstraints = NO;
    [v addSubview:iv];
    [NSLayoutConstraint activateConstraints:@[
        [iv.centerXAnchor constraintEqualToAnchor:v.centerXAnchor],
        [iv.centerYAnchor constraintEqualToAnchor:v.centerYAnchor],
    ]];
    return v;
}
- (UIStackView *)dashCard:(UIColor *)bg border:(UIColor *)border pad:(CGFloat)pad {
    UIView *card = [[UIView alloc] init];
    card.backgroundColor = bg;
    card.layer.cornerRadius = 18;
    card.layer.borderWidth = 1;
    card.layer.borderColor = border.CGColor;
    UIStackView *inner = [[UIStackView alloc] init];
    inner.axis = UILayoutConstraintAxisVertical;
    inner.spacing = 8;
    inner.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:inner];
    [NSLayoutConstraint activateConstraints:@[
        [inner.topAnchor constraintEqualToAnchor:card.topAnchor constant:pad],
        [inner.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-pad],
        [inner.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:pad],
        [inner.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-pad],
    ]];
    [self.stack addArrangedSubview:card];
    return inner;
}
- (UIStackView *)dashRow:(NSArray<UIView *> *)views spacing:(CGFloat)spacing {
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:views];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = spacing;
    row.alignment = UIStackViewAlignmentCenter;
    return row;
}
- (UILabel *)dashChip:(NSString *)text {
    UILabel *l = [self label:[NSString stringWithFormat:@"  ● %@  ", text]
                        size:12 weight:UIFontWeightSemibold color:kGreen() mono:NO];
    l.backgroundColor = SRColor(0x12241A);
    l.layer.cornerRadius = 12;
    l.layer.masksToBounds = YES;
    l.layer.borderWidth = 1;
    l.layer.borderColor = SRColor(0x1E4630).CGColor;
    [l.heightAnchor constraintEqualToConstant:24].active = YES;
    [l setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [l setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    return l;
}
- (UIStackView *)dashStat:(NSString *)title value:(UILabel **)out {
    UIStackView *col = [[UIStackView alloc] init];
    col.axis = UILayoutConstraintAxisVertical;
    col.spacing = 2;
    [col addArrangedSubview:[self label:title size:11 weight:UIFontWeightRegular
                                  color:kMuted() mono:NO]];
    UILabel *v = [self label:@"—" size:16 weight:UIFontWeightBold color:kText() mono:NO];
    [col addArrangedSubview:v];
    *out = v;
    return col;
}
- (UIStackView *)dashTile:(NSString *)icon title:(NSString *)title
                      big:(UILabel **)big sub:(UILabel **)sub extra:(UIView *)extra {
    UIView *card = [[UIView alloc] init];
    card.backgroundColor = kDashCard();
    card.layer.cornerRadius = 18;
    card.layer.borderWidth = 1;
    card.layer.borderColor = kDashBorder().CGColor;
    UIStackView *inner = [[UIStackView alloc] init];
    inner.axis = UILayoutConstraintAxisVertical;
    inner.spacing = 6;
    inner.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:inner];
    [NSLayoutConstraint activateConstraints:@[
        [inner.topAnchor constraintEqualToAnchor:card.topAnchor constant:14],
        [inner.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14],
        [inner.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [inner.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
        [card.heightAnchor constraintGreaterThanOrEqualToConstant:132],
    ]];
    [inner addArrangedSubview:[self dashRow:@[
        [self dashIconBox:icon size:28 icon:15 bg:SRColor(0x1B1E27)
                   border:kDashBorder() color:kText()],
        [self label:title size:11 weight:UIFontWeightBold color:kMuted() mono:NO],
    ] spacing:8]];
    UILabel *b = [self label:@"—" size:30 weight:UIFontWeightBold color:kText() mono:NO];
    [inner addArrangedSubview:b];
    UILabel *s = [self label:@"—" size:12 weight:UIFontWeightRegular color:kMuted() mono:NO];
    [inner addArrangedSubview:s];
    if (extra) [inner addArrangedSubview:extra];
    *big = b; *sub = s;
    // Wrap so the tile can sit in an equal-width row.
    UIStackView *wrap = [[UIStackView alloc] initWithArrangedSubviews:@[card]];
    wrap.axis = UILayoutConstraintAxisVertical;
    return wrap;
}

- (void)buildDashboard {
    [UIDevice currentDevice].batteryMonitoringEnabled = YES;
    // Header: icon + SIM Relay / GATEWAY / ● This phone holds the SIM,
    // bell + GW avatar on the right.
    UIStackView *titles = [[UIStackView alloc] init];
    titles.axis = UILayoutConstraintAxisVertical;
    titles.spacing = 1;
    [titles addArrangedSubview:[self label:@"SIM Relay" size:20 weight:UIFontWeightBold
                                     color:kText() mono:NO]];
    [titles addArrangedSubview:[self label:@"G A T E W A Y" size:10 weight:UIFontWeightSemibold
                                     color:kMuted() mono:NO]];
    UILabel *holds = [self label:@"● This phone holds the SIM" size:12
                          weight:UIFontWeightRegular color:kMuted() mono:NO];
    [titles addArrangedSubview:holds];
    UIView *spacer = [[UIView alloc] init];
    [spacer setContentHuggingPriority:UILayoutPriorityDefaultLow
                              forAxis:UILayoutConstraintAxisHorizontal];
    UILabel *avatar = [self label:@"GW" size:14 weight:UIFontWeightBold color:kText() mono:NO];
    avatar.textAlignment = NSTextAlignmentCenter;
    avatar.backgroundColor = SRColor(0x1B1E27);
    avatar.layer.cornerRadius = 20;
    avatar.layer.masksToBounds = YES;
    avatar.layer.borderWidth = 1;
    avatar.layer.borderColor = kDashBorder().CGColor;
    [avatar.widthAnchor constraintEqualToConstant:40].active = YES;
    [avatar.heightAnchor constraintEqualToConstant:40].active = YES;
    UIStackView *header = [self dashRow:@[
        [self dashIconBox:@"cpu" size:46 icon:24 bg:kDashCard()
                   border:kDashBorder() color:kText()],
        titles, spacer,
        [self dashIconBox:@"bell" size:40 icon:18 bg:kDashCard()
                   border:kDashBorder() color:kText()],
        avatar,
    ] spacing:10];
    [self.stack addArrangedSubview:header];
    self.homeAnchor = header;

    // Hero card.
    UIStackView *hero = [self dashCard:kDashCard() border:kDashBorder() pad:18];
    self.heroChip = [self dashChip:@"Checking"];
    self.heroMeta = [self label:[NSString stringWithFormat:@"v%@ · —", kAppVersion]
                           size:11 weight:UIFontWeightRegular color:kMuted() mono:YES];
    self.heroMeta.textAlignment = NSTextAlignmentRight;
    [hero addArrangedSubview:[self dashRow:@[self.heroChip, self.heroMeta] spacing:8]];
    self.heroTitle = [self label:@"Relay …" size:36 weight:UIFontWeightBold
                           color:kText() mono:NO];
    [hero addArrangedSubview:self.heroTitle];
    [hero addArrangedSubview:[self label:@"SIM • Encrypted • Voice Bridge" size:14
                                  weight:UIFontWeightRegular color:kMuted() mono:NO]];
    UILabel *wave = [self label:@"        . - : = + * # * + = : - .\n"
                                @"   . - : = + * # # # * + = : - .   . - :\n"
                                @". - : = + * # * + = : - .      . - : = + *"
                           size:10 weight:UIFontWeightRegular color:kGreen() mono:YES];
    wave.alpha = 0.75;
    [hero addArrangedSubview:wave];
    UILabel *callV, *clientsV, *pathV;
    UIStackView *stats = [self dashRow:@[
        [self dashStat:@"Call state" value:&callV],
        [self dashStat:@"Clients" value:&clientsV],
        [self dashStat:@"Path" value:&pathV],
    ] spacing:12];
    stats.distribution = UIStackViewDistributionFillEqually;
    stats.alignment = UIStackViewAlignmentTop;
    [hero addArrangedSubview:stats];
    self.heroCall = callV; self.heroClients = clientsV; self.heroPath = pathV;

    // Overview.
    UILabel *ov = [self label:@"O V E R V I E W" size:11 weight:UIFontWeightBold
                        color:kMuted() mono:NO];
    UIButton *viewAll = [UIButton buttonWithType:UIButtonTypeCustom];
    [viewAll setTitle:@"View all  ›" forState:UIControlStateNormal];
    [viewAll setTitleColor:kMuted() forState:UIControlStateNormal];
    viewAll.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
    [viewAll addTarget:self action:@selector(navMoreTapped)
      forControlEvents:UIControlEventTouchUpInside];
    UIView *sp2 = [[UIView alloc] init];
    [sp2 setContentHuggingPriority:UILayoutPriorityDefaultLow
                           forAxis:UILayoutConstraintAxisHorizontal];
    [self.stack addArrangedSubview:[self dashRow:@[ov, sp2, viewAll] spacing:8]];

    self.batteryBar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.batteryBar.progressTintColor = kGreenBright();
    self.batteryBar.trackTintColor = SRColor(0x262A35);
    self.signalBars = [self label:@"▂ ▄ ▆ █" size:18 weight:UIFontWeightBold
                            color:kGreen() mono:YES];
    self.clientsDots = [self label:@"● ● ●" size:13 weight:UIFontWeightBold
                             color:kGreen() mono:NO];
    UILabel *audioWave = [self label:@"▁▃▅▇▅▃▁▃▅▇▅▃▁▃▅▇▅▃" size:13
                              weight:UIFontWeightBold color:kGreen() mono:YES];
    UILabel *bBig, *bSub, *sBig, *sSub, *cBig, *cSub, *aBig, *aSub;
    UIStackView *row1 = [self dashRow:@[
        [self dashTile:@"battery.100" title:@"BATTERY" big:&bBig sub:&bSub extra:self.batteryBar],
        [self dashTile:@"antenna.radiowaves.left.and.right" title:@"SIGNAL" big:&sBig sub:&sSub extra:self.signalBars],
    ] spacing:12];
    row1.distribution = UIStackViewDistributionFillEqually;
    row1.alignment = UIStackViewAlignmentFill;
    [self.stack addArrangedSubview:row1];
    UIStackView *row2 = [self dashRow:@[
        [self dashTile:@"person.2.fill" title:@"CLIENTS" big:&cBig sub:&cSub extra:self.clientsDots],
        [self dashTile:@"waveform" title:@"AUDIO" big:&aBig sub:&aSub extra:audioWave],
    ] spacing:12];
    row2.distribution = UIStackViewDistributionFillEqually;
    row2.alignment = UIStackViewAlignmentFill;
    [self.stack addArrangedSubview:row2];
    self.batteryBig = bBig; self.batterySub = bSub;
    self.signalBig = sBig; self.signalSub = sSub;
    self.clientsBig = cBig; self.clientsSub = cSub;
    self.audioBig = aBig; self.audioSub = aSub;

    // Doctor card (green).
    UIStackView *doc = [self dashCard:SRColor(0x0C2417) border:SRColor(0x1E4630) pad:16];
    UIStackView *docTitles = [[UIStackView alloc] init];
    docTitles.axis = UILayoutConstraintAxisVertical;
    docTitles.spacing = 2;
    [docTitles addArrangedSubview:[self label:@"Doctor" size:20 weight:UIFontWeightBold
                                        color:kText() mono:NO]];
    self.doctorSub = [self label:@"Checking systems…" size:13
                          weight:UIFontWeightRegular color:SRColor(0xA7C4B2) mono:NO];
    [docTitles addArrangedSubview:self.doctorSub];
    [doc addArrangedSubview:[self dashRow:@[
        [self dashIconBox:@"cross.case.fill" size:46 icon:24 bg:SRColor(0x123B24)
                   border:SRColor(0x1E4630) color:kGreenBright()],
        docTitles,
    ] spacing:12]];
    self.chipSIM = [self dashChip:@"SIM …"];
    self.chipLink = [self dashChip:@"Link …"];
    self.chipAudio = [self dashChip:@"Audio …"];
    UIButton *run = [UIButton buttonWithType:UIButtonTypeCustom];
    [run setTitle:@"Run diagnostics  →" forState:UIControlStateNormal];
    [run setTitleColor:SRColor(0x06210F) forState:UIControlStateNormal];
    [run setTitleColor:kMuted() forState:UIControlStateDisabled];
    run.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    run.backgroundColor = kGreenBright();
    run.layer.cornerRadius = 18;
    run.contentEdgeInsets = UIEdgeInsetsMake(8, 14, 8, 14);
    [run.heightAnchor constraintEqualToConstant:36].active = YES;
    [run addTarget:self action:@selector(doctorTapped)
  forControlEvents:UIControlEventTouchUpInside];
    [self.actionButtons addObject:run];
    UIView *sp3 = [[UIView alloc] init];
    [sp3 setContentHuggingPriority:UILayoutPriorityDefaultLow
                           forAxis:UILayoutConstraintAxisHorizontal];
    [doc addArrangedSubview:[self dashRow:@[self.chipSIM, self.chipLink, self.chipAudio, sp3, run]
                                  spacing:8]];

    // Recent activity.
    UILabel *ra = [self label:@"R E C E N T   A C T I V I T Y" size:11
                       weight:UIFontWeightBold color:kMuted() mono:NO];
    UILabel *live = [self label:@"Live  ●" size:12 weight:UIFontWeightRegular
                          color:kMuted() mono:NO];
    UIView *sp4 = [[UIView alloc] init];
    [sp4 setContentHuggingPriority:UILayoutPriorityDefaultLow
                           forAxis:UILayoutConstraintAxisHorizontal];
    [self.stack addArrangedSubview:[self dashRow:@[ra, sp4, live] spacing:8]];
    UIStackView *act = [self dashCard:kDashCard() border:kDashBorder() pad:14];
    self.activityLabel = [self label:@"● Checking gateway status…" size:13
                              weight:UIFontWeightRegular color:kText() mono:NO];
    [act addArrangedSubview:self.activityLabel];
    [self applyBattery];
}

- (void)applyBattery {
    float lvl = [UIDevice currentDevice].batteryLevel;
    UIDeviceBatteryState st = [UIDevice currentDevice].batteryState;
    if (lvl < 0) {
        self.batteryBig.text = @"—";
        self.batterySub.text = @"Battery level unavailable";
        self.batteryBar.progress = 0;
        return;
    }
    self.batteryBig.text = [NSString stringWithFormat:@"%d%%", (int)lrintf(lvl * 100)];
    self.batterySub.text = (st == UIDeviceBatteryStateCharging ||
                            st == UIDeviceBatteryStateFull)
        ? @"Charging" : @"On battery";
    self.batteryBar.progress = lvl;
}

- (void)setChip:(UILabel *)chip text:(NSString *)text ok:(BOOL)ok {
    chip.text = [NSString stringWithFormat:@"  ● %@  ", text];
    chip.textColor = ok ? kGreen() : kWarn();
    chip.layer.borderColor = (ok ? SRColor(0x1E4630) : SRColor(0x4A3D14)).CGColor;
    chip.backgroundColor = ok ? SRColor(0x12241A) : SRColor(0x241E0C);
}

// d keys (all optional): ctrlUp sbUp audUp helperUp bridgeUp bridgeConn
// relayActive bypass callStatus phoneClients phoneClientNames feederCount downPeak upPeak
// signalLevel carrier host
- (void)applyDashboard:(NSDictionary *)d {
    [self applyBattery];
    BOOL ctrl = [d[@"ctrlUp"] boolValue], sb = [d[@"sbUp"] boolValue];
    BOOL aud = [d[@"audUp"] boolValue], helper = [d[@"helperUp"] boolValue];
    BOOL bridge = [d[@"bridgeUp"] boolValue], conn = [d[@"bridgeConn"] boolValue];
    BOOL relay = [d[@"relayActive"] boolValue], bypass = [d[@"bypass"] boolValue];
    BOOL online = ctrl && sb && aud && bridge;
    [self setChip:self.heroChip text:online ? @"Connected" : @"Check status" ok:online];
    self.heroTitle.text = online ? @"Relay Online" : @"Relay Offline";
    NSString *host = [d[@"host"] isKindOfClass:[NSString class]] ? d[@"host"] : nil;
    self.heroMeta.text = [NSString stringWithFormat:@"v%@ · %@",
                          kAppVersion, host.length ? host : @"no Wi-Fi IP"];
    static NSDictionary *names = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = @{@0: @"Idle", @1: @"Active", @2: @"Holding", @3: @"Dialing",
                  @4: @"Ringing", @6: @"Ended", @7: @"Missed"};
    });
    NSNumber *cs = [d[@"callStatus"] isKindOfClass:[NSNumber class]] ? d[@"callStatus"] : nil;
    self.heroCall.text = cs ? (names[cs] ?: @"Unknown") : @"—";
    NSNumber *clients = [d[@"phoneClients"] isKindOfClass:[NSNumber class]] ? d[@"phoneClients"] : nil;
    NSString *clientNames = [d[@"phoneClientNames"] isKindOfClass:[NSString class]] ? d[@"phoneClientNames"] : nil;
    self.heroClients.text = clients ? clients.stringValue : @"—";
    self.heroPath.text = bypass ? @"Bypass" : (relay ? @"Relay" : @"Idle");
    // Signal (SpringBoard telephony; honest placeholder when unavailable).
    NSNumber *sig = [d[@"signalLevel"] isKindOfClass:[NSNumber class]] ? d[@"signalLevel"] : nil;
    NSString *carrier = [d[@"carrier"] isKindOfClass:[NSString class]] ? d[@"carrier"] : nil;
    if (sig && sig.intValue >= 0) {
        NSArray *words = @[@"No signal", @"Weak", @"Fair", @"Good", @"Excellent"];
        NSArray *bars = @[@"▁", @"▂", @"▂ ▄", @"▂ ▄ ▆", @"▂ ▄ ▆ █"];
        int s = MIN(MAX(sig.intValue, 0), 4);
        self.signalBig.text = words[s];
        self.signalBars.text = bars[s];
        self.signalSub.text = carrier.length ? carrier : @"Cellular signal";
    } else {
        self.signalBig.text = @"—";
        self.signalBars.text = @"▁";
        self.signalSub.text = @"Check status bar";
    }
    self.clientsBig.text = clients ? clients.stringValue : @"—";
    self.clientsSub.text = clients
        ? (clientNames.length ? clientNames : (clients.intValue == 1 ? @"Phone connected now" : @"Phones connected now"))
        : @"Waiting for bridge client list";
    self.clientsDots.text = !clients ? @"○ ○ ○"
        : clients.intValue >= 3 ? @"● ● ●"
        : clients.intValue == 2 ? @"● ● ○"
        : clients.intValue == 1 ? @"● ○ ○" : @"○ ○ ○";
    self.audioBig.text = bypass ? @"Bypass" : (aud && conn ? @"Ready" : @"Check");
    self.audioSub.text = [NSString stringWithFormat:@"Down pk %@ · Up pk %@",
                          d[@"downPeak"] ?: @"—", d[@"upPeak"] ?: @"—"];
    BOOL simOK = sb, linkOK = ctrl && bridge, audioOK = aud && conn && !bypass;
    [self setChip:self.chipSIM text:simOK ? @"SIM OK" : @"SIM ?" ok:simOK];
    [self setChip:self.chipLink text:linkOK ? @"Link OK" : @"Link ?" ok:linkOK];
    [self setChip:self.chipAudio text:bypass ? @"Bypass ON" : (audioOK ? @"Audio OK" : @"Audio ?")
               ok:audioOK];
    self.doctorSub.text = (online && helper && !bypass)
        ? @"All systems healthy" : @"Tap Run diagnostics to find the culprit";
    self.activityLabel.text = [NSString stringWithFormat:
        @"● Call: %@ · Bridge: %@\n● Audio gate: %@\n● Helper: %@ · Last action: %@",
        self.heroCall.text, bridge ? @"running" : @"not running",
        bypass ? @"BYPASS (normal calls untouched)"
               : (relay ? @"ACTIVE (XS owns call, gateway silent)"
                        : @"BYPASS (normal calls untouched)"),
        helper ? @"alive" : @"not reachable",
        self.lastActionTitle.length ? self.lastActionTitle : @"none yet"];
}

// Floating pill nav overlay: Home / Relay / SIMs / Logs / More.
- (void)buildNavPill {
    UIView *pill = [[UIView alloc] init];
    pill.backgroundColor = [SRColor(0x16181F) colorWithAlphaComponent:0.97];
    pill.layer.cornerRadius = 32;
    pill.layer.borderWidth = 1;
    pill.layer.borderColor = kDashBorder().CGColor;
    pill.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:pill];
    [NSLayoutConstraint activateConstraints:@[
        [pill.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [pill.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
        [pill.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-10],
        [pill.heightAnchor constraintEqualToConstant:64],
    ]];
    NSArray *items = @[@[@"⌂", @"Home"], @[@"◎", @"Relay"], @[@"▦", @"SIMs"],
                       @[@"☰", @"Logs"], @[@"•••", @"More"]];
    NSArray *sels = @[@"navHomeTapped", @"navRelayTapped", @"navSIMsTapped",
                      @"navLogsTapped", @"navMoreTapped"];
    self.navButtons = [NSMutableArray array];
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 4;
    row.distribution = UIStackViewDistributionFillEqually;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [pill addSubview:row];
    [NSLayoutConstraint activateConstraints:@[
        [row.topAnchor constraintEqualToAnchor:pill.topAnchor constant:6],
        [row.bottomAnchor constraintEqualToAnchor:pill.bottomAnchor constant:-6],
        [row.leadingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:6],
        [row.trailingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:-6],
    ]];
    for (NSUInteger i = 0; i < items.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.titleLabel.numberOfLines = 2;
        b.titleLabel.textAlignment = NSTextAlignmentCenter;
        b.titleLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
        [b setTitle:[NSString stringWithFormat:@"%@\n%@", items[i][0], items[i][1]]
           forState:UIControlStateNormal];
        b.layer.cornerRadius = 26;
        [b addTarget:self action:NSSelectorFromString(sels[i])
    forControlEvents:UIControlEventTouchUpInside];
        [row addArrangedSubview:b];
        [self.navButtons addObject:b];
    }
    [self selectNav:0];
    self.scrollView.contentInset = UIEdgeInsetsMake(0, 0, 92, 0);
}
- (void)selectNav:(NSInteger)idx {
    for (NSUInteger i = 0; i < self.navButtons.count; i++) {
        UIButton *b = self.navButtons[i];
        BOOL sel = ((NSInteger)i == idx);
        b.backgroundColor = sel ? [UIColor whiteColor] : [UIColor clearColor];
        [b setTitleColor:sel ? SRColor(0x0B0C0E) : kMuted() forState:UIControlStateNormal];
    }
}
- (void)scrollToAnchor:(UIView *)anchor nav:(NSInteger)idx {
    [self selectNav:idx];
    if (!anchor || idx == 0) {
        [self.scrollView setContentOffset:CGPointMake(0, -self.scrollView.contentInset.top)
                                 animated:YES];
        return;
    }
    CGRect r = [anchor convertRect:anchor.bounds toView:self.scrollView];
    CGFloat maxY = MAX(0, self.scrollView.contentSize.height -
                       self.scrollView.bounds.size.height + 92);
    CGFloat y = MIN(MAX(0, r.origin.y - 12), maxY);
    [self.scrollView setContentOffset:CGPointMake(0, y) animated:YES];
}
// Separate pages: each pill item shows ONLY its related cards.
- (void)showPage:(NSInteger)idx {
    [self selectNav:idx];
    for (NSUInteger i = 0; i < self.pageViews.count; i++)
        for (UIView *v in self.pageViews[i]) v.hidden = ((NSInteger)i != idx);
    [self.scrollView setContentOffset:CGPointMake(0, -self.scrollView.contentInset.top) animated:NO];
}
- (void)navHomeTapped { [self showPage:0]; }
- (void)navRelayTapped { [self showPage:1]; }
- (void)navSIMsTapped { [self showPage:2]; }
- (void)navLogsTapped { [self showPage:3]; }
- (void)navMoreTapped { [self showPage:4]; }

- (void)viewDidLoad {
    [super viewDidLoad];
    SRBreadcrumb(@"viewDidLoad start (launch is read-only, no spawn/revive)");
    self.view.backgroundColor = kBG();
    self.rowValues = [NSMutableDictionary dictionary];
    self.actionButtons = [NSMutableArray array];
    self.lastActionTitle = @"";
    self.lastActionOutput = @"(no action run yet)";
    self.bridgeLogTail = @"(not read yet)";

    UIScrollView *scroll = [[UIScrollView alloc] init];
    self.scrollView = scroll;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    [self.view addSubview:scroll];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];

    self.stack = [[UIStackView alloc] init];
    self.stack.axis = UILayoutConstraintAxisVertical;
    self.stack.spacing = 14;
    self.stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:self.stack];
    [NSLayoutConstraint activateConstraints:@[
        [self.stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:16],
        [self.stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-24],
        [self.stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:16],
        [self.stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-16],
        [self.stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-32],
    ]];

    // Dashboard (identical to Android gateway dashboard), functional
    // cards below unchanged.
    [self buildDashboard];
    NSUInteger homeCount = self.stack.arrangedSubviews.count;

    // Doctor verdict card (plain-English culprit summary)
    UIStackView *verdictCard = [self cardWithTitle:@"CULPRIT / DIAGNOSTICS"];
    self.verdictLabel = [self label:@"Tap Run Doctor to inspect callservicesd (18765), SpringBoard tel (18767), mediaserverd audio-diag (18769), bypass/gate flags, TLS CA bundle, and bridge log."
                              size:13 weight:UIFontWeightRegular color:kWarn() mono:NO];
    [verdictCard addArrangedSubview:self.verdictLabel];
    [verdictCard addArrangedSubview:[self buttonRow:@[
        [self button:@"Run Doctor (Find Culprit)" action:@selector(doctorTapped) accent:YES],
        [self button:@"Copy Diagnostics" action:@selector(copyDiagnosticsTapped) accent:NO],
    ]]];

    // Busy line
    UIStackView *busyRow = [[UIStackView alloc] init];
    busyRow.axis = UILayoutConstraintAxisHorizontal;
    busyRow.spacing = 8;
    busyRow.alignment = UIStackViewAlignmentCenter;
    self.spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.color = kAccent();
    self.busyLabel = [self label:@"Ready." size:13 weight:UIFontWeightRegular
                           color:kMuted() mono:NO];
    [busyRow addArrangedSubview:self.spinner];
    [busyRow addArrangedSubview:self.busyLabel];
    // Floating-pill style status bar, like the XS client dock/pill.
    UIView *pill = [[UIView alloc] init];
    pill.backgroundColor = SRColor(0x1E2129);
    pill.layer.cornerRadius = 22;
    pill.layer.borderWidth = 1;
    pill.layer.borderColor = kBorder().CGColor;
    busyRow.translatesAutoresizingMaskIntoConstraints = NO;
    [pill addSubview:busyRow];
    [NSLayoutConstraint activateConstraints:@[
        [busyRow.topAnchor constraintEqualToAnchor:pill.topAnchor constant:10],
        [busyRow.bottomAnchor constraintEqualToAnchor:pill.bottomAnchor constant:-10],
        [busyRow.leadingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:16],
        [busyRow.trailingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:-16],
    ]];
    [self.stack addArrangedSubview:pill];

    // Actions (stripped to working controls + debugging tools only)
    UIStackView *actions = [self cardWithTitle:@"SETUP & REPAIR"];
    self.relayAnchor = actions.superview;
    [actions addArrangedSubview:[self buttonRow:@[
        [self button:@"Install / Repair" action:@selector(installTapped) accent:YES],
        [self button:@"Repair Sockets" action:@selector(repairTapped) accent:NO],
    ]]];
    [actions addArrangedSubview:[self buttonRow:@[
        [self button:@"Respring (load 18767)" action:@selector(respringTapped) accent:NO],
        [self button:@"Userspace Reboot" action:@selector(userspaceTapped) accent:NO],
    ]]];
    [actions addArrangedSubview:[self buttonRow:@[
        [self button:@"Start Bridge" action:@selector(startTapped) accent:NO],
        [self button:@"Restart Bridge" action:@selector(restartTapped) accent:NO],
        [self button:@"Stop Bridge" action:@selector(stopTapped) accent:NO],
    ]]];
    [actions addArrangedSubview:[self button:@"Refresh Status (safe, never kills audio)"
                                      action:@selector(refreshTapped) accent:NO]];

    UIStackView *audioCard = [self cardWithTitle:@"AUDIO & DEBUG SWITCHES"];
    [audioCard addArrangedSubview:[self buttonRow:@[
        [self button:@"Relay Audio ON" action:@selector(bypassOffTapped) accent:NO],
        [self button:@"Bypass (Normal Calls)" action:@selector(bypassOnTapped) accent:NO],
    ]]];
    [audioCard addArrangedSubview:[self buttonRow:@[
        [self button:@"Diag ON" action:@selector(diagOnTapped) accent:NO],
        [self button:@"Diag OFF" action:@selector(diagOffTapped) accent:NO],
    ]]];
    [audioCard addArrangedSubview:[self buttonRow:@[
        [self button:@"Diag Tone ON" action:@selector(diagToneTapped) accent:NO],
        [self button:@"Diag Tone OFF" action:@selector(diagToneOffTapped) accent:NO],
    ]]];
    [audioCard addArrangedSubview:[self buttonRow:@[
        [self button:@"Socket Ping" action:@selector(pingTapped) accent:NO],
        [self button:@"Send Tone to XS" action:@selector(testToneTapped) accent:NO],
    ]]];
    self.numberField = [[UITextField alloc] init];
    self.numberField.placeholder = @"Dial test number, e.g. +923001234567";
    self.numberField.keyboardType = UIKeyboardTypePhonePad;
    self.numberField.returnKeyType = UIReturnKeyDone;
    self.numberField.delegate = self;
    self.numberField.textColor = kText();
    self.numberField.font = [UIFont monospacedSystemFontOfSize:16 weight:UIFontWeightRegular];
    self.numberField.backgroundColor = SRColor(0x22252E);
    self.numberField.layer.cornerRadius = 10;
    self.numberField.layer.borderWidth = 1;
    self.numberField.layer.borderColor = kBorder().CGColor;
    self.numberField.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 12, 1)];
    self.numberField.leftViewMode = UITextFieldViewModeAlways;
    [self.numberField.heightAnchor constraintEqualToConstant:48].active = YES;
    [audioCard addArrangedSubview:self.numberField];
    [audioCard addArrangedSubview:[self button:@"Dial Test (checks 18765->18767 only; dial from XS for audio)"
                                        action:@selector(dialTapped) accent:NO]];

    // Pairing
    UIStackView *pair = [self cardWithTitle:@"PAIRING (from /var/jb/etc/simrelay/gateway.json)"];
    self.simsAnchor = pair.superview;
    self.pairCodeLabel = [self label:@"Code: —" size:26 weight:UIFontWeightBold
                               color:kText() mono:YES];
    [pair addArrangedSubview:self.pairCodeLabel];
    self.pairHostLabel = [self label:@"Host (en0): —" size:14 weight:UIFontWeightRegular
                               color:kText() mono:YES];
    [pair addArrangedSubview:self.pairHostLabel];
    self.pairRelayLabel = [self label:@"Relay: —" size:13 weight:UIFontWeightRegular
                                color:kMuted() mono:YES];
    [pair addArrangedSubview:self.pairRelayLabel];

    UIView *qrBox = [[UIView alloc] init];
    qrBox.backgroundColor = [UIColor whiteColor];
    qrBox.layer.cornerRadius = 12;
    [qrBox.heightAnchor constraintEqualToConstant:244].active = YES;
    self.qrView = [[UIImageView alloc] init];
    self.qrView.contentMode = UIViewContentModeScaleAspectFit;
    self.qrView.translatesAutoresizingMaskIntoConstraints = NO;
    self.qrView.layer.magnificationFilter = kCAFilterNearest;
    [qrBox addSubview:self.qrView];
    self.qrPlaceholder = [self label:@"No pairing config yet.\nInstall / Repair, then Start Bridge —\n"
                                     @"the bridge creates gateway.json on first start."
                                size:13 weight:UIFontWeightRegular
                               color:SRColor(0x444444) mono:NO];
    self.qrPlaceholder.textAlignment = NSTextAlignmentCenter;
    self.qrPlaceholder.translatesAutoresizingMaskIntoConstraints = NO;
    [qrBox addSubview:self.qrPlaceholder];
    [NSLayoutConstraint activateConstraints:@[
        [self.qrView.centerXAnchor constraintEqualToAnchor:qrBox.centerXAnchor],
        [self.qrView.centerYAnchor constraintEqualToAnchor:qrBox.centerYAnchor],
        [self.qrView.widthAnchor constraintEqualToConstant:220],
        [self.qrView.heightAnchor constraintEqualToConstant:220],
        [self.qrPlaceholder.centerXAnchor constraintEqualToAnchor:qrBox.centerXAnchor],
        [self.qrPlaceholder.centerYAnchor constraintEqualToAnchor:qrBox.centerYAnchor],
        [self.qrPlaceholder.leadingAnchor constraintGreaterThanOrEqualToAnchor:qrBox.leadingAnchor constant:16],
        [self.qrPlaceholder.trailingAnchor constraintLessThanOrEqualToAnchor:qrBox.trailingAnchor constant:-16],
    ]];
    [pair addArrangedSubview:qrBox];

    self.payloadView = [[UITextView alloc] init];
    self.payloadView.editable = NO;
    self.payloadView.selectable = YES;
    self.payloadView.backgroundColor = SRColor(0x0F1013);
    self.payloadView.textColor = kMuted();
    self.payloadView.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.payloadView.layer.cornerRadius = 10;
    self.payloadView.text = @"QR payload will appear here (contains the pairing secret — "
                            @"treat it like a password).";
    [self.payloadView.heightAnchor constraintEqualToConstant:58].active = YES;
    [pair addArrangedSubview:self.payloadView];
    [pair addArrangedSubview:[self button:@"Copy Pairing Payload"
                                   action:@selector(copyPayloadTapped) accent:NO]];

    // Status
    UIStackView *status = [self cardWithTitle:@"STATUS"];
    self.moreAnchor = status.superview;
    [self addStatusRow:status key:@"jailbreak" title:@"Jailbreak (/var/jb)"];
    [self addStatusRow:status key:@"python" title:@"Python 3 (/var/jb/usr/bin/python3)"];
    [self addStatusRow:status key:@"tweak" title:@"Tweak package (dpkg)"];
    [self addStatusRow:status key:@"ctrl" title:@"Control link (callservicesd 18765)"];
    [self addStatusRow:status key:@"sb" title:@"Dial link (SpringBoard 18767)"];
    [self addStatusRow:status key:@"audio" title:@"Audio diag (mediaserverd 18769)"];
    [self addStatusRow:status key:@"helper" title:@"Root helper daemon"];
    [self addStatusRow:status key:@"bridge" title:@"Bridge daemon (launchctl)"];
    [self addStatusRow:status key:@"logfresh" title:@"Bridge log freshness"];
    [self addStatusRow:status key:@"config" title:@"Config (gateway.json)"];
    [self addStatusRow:status key:@"bundled" title:@"Bundled gateway files (in this app)"];
    [self addStatusRow:status key:@"app" title:@"This app"];

    // Logs
    UIStackView *logs = [self cardWithTitle:@"LOGS"];
    self.logsAnchor = logs.superview;
    self.logView = [[UITextView alloc] init];
    self.logView.editable = NO;
    self.logView.selectable = YES;
    self.logView.backgroundColor = SRColor(0x0F1013);
    self.logView.textColor = SRColor(0xD6DAE2);
    self.logView.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.logView.layer.cornerRadius = 10;
    [self.logView.heightAnchor constraintEqualToConstant:340].active = YES;
    [logs addArrangedSubview:self.logView];

    [self updateLogView];
    {   // Page map: Home=dashboard, Relay=verdict+setup+audio,
        // SIMs=pairing, Logs=logs, More=status. Busy pill always visible.
        NSArray<UIView *> *all = self.stack.arrangedSubviews;
        NSMutableArray *home = [NSMutableArray array];
        for (NSUInteger i = 0; i < homeCount && i < all.count; i++) [home addObject:all[i]];
        self.pageViews = @[home,
            @[verdictCard.superview, actions.superview, audioCard.superview],
            @[pair.superview], @[logs.superview], @[status.superview]];
    }
    [self buildNavPill];
    [self showPage:0];
    SRBreadcrumb(@"viewDidLoad done — read-only refresh only (v0.5.27)");
    [self setBusy:NO text:@"Checking status (read-only)..."];
    // Read-only refresh on launch: never spawns/restarts behind the user's
    // back and never probes 18766. Use Repair / Respring / Userspace Reboot
    // explicitly when Doctor points out a missing leg.
    [self refreshStatus];
    // UI heartbeat: if watchdog/jetsam kills us, last heartbeat in Logs
    // shows exactly when main thread stopped responding.
    __block int beats = 0;
    NSTimer *hb = [NSTimer timerWithTimeInterval:5 repeats:YES block:^(NSTimer *t) {
        if (++beats <= 12) SRBreadcrumb([NSString stringWithFormat:@"heartbeat %d busy=%d", beats, self.busy]);
    }];
    [[NSRunLoop mainRunLoop] addTimer:hb forMode:NSRunLoopCommonModes];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

- (void)setBusy:(BOOL)busy text:(NSString *)text {
    _busy = busy;
    for (UIButton *b in self.actionButtons) b.enabled = !busy;
    if (busy) [self.spinner startAnimating]; else [self.spinner stopAnimating];
    if (text.length) self.busyLabel.text = text;
}

- (void)updateLogView {
    self.logView.text = [NSString stringWithFormat:
        @"=== Breadcrumb / crash log (previous launches) ===\n%@\n\n=== Bridge log tail (%@) ===\n%@\n\n=== Last action: %@ ===\n%@",
        SRReadBreadcrumbs(),
        kBridgeLog, self.bridgeLogTail ?: @"(none)",
        self.lastActionTitle.length ? self.lastActionTitle : @"(none yet)",
        self.lastActionOutput ?: @""];
}

- (void)showAlert:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK"
        style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

// Run work on a background queue, show its output, optionally refresh after.
- (void)performAction:(NSString *)title refreshAfter:(BOOL)refresh
                 work:(NSString *(^)(void))work {
    if (self.busy) return;
    [self.view endEditing:YES];
    [self setBusy:YES text:[NSString stringWithFormat:@"Working: %@ …", title]];
    SRBreadcrumb([NSString stringWithFormat:@"action start: %@", title]);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *output = nil;
        @try { output = work() ?: @"(no output)"; }
        @catch (NSException *e) {
            output = [NSString stringWithFormat:@"[app] Caught exception in %@: %@: %@\nStack: %@",
                      title, e.name, e.reason, e.callStackSymbols];
            SRBreadcrumb(output);
        }
        SRBreadcrumb([NSString stringWithFormat:@"action done: %@", title]);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.lastActionTitle = title;
            self.lastActionOutput = output;
            [self updateLogView];
            [self setBusy:NO text:[NSString stringWithFormat:@"Done: %@. Output in Logs below.", title]];
            if (refresh) [self refreshStatus];
        });
    });
}

- (NSString *)bundledGatewayDir {
    return [[NSBundle mainBundle].bundlePath stringByAppendingPathComponent:@"gateway"];
}

- (NSArray<NSString *> *)bundledFileNames {
    return @[@"com.simrelay.iphone7gateway.deb", @"simrelay_bridge.py",
             @"com.simrelay.bridge.plist", @"install-on-phone.sh"];
}

// ---------------------------------------------------------------------------
// Actions
// ---------------------------------------------------------------------------

- (void)installTapped {
    NSString *dir = [self bundledGatewayDir];
    NSMutableArray<NSString *> *missing = [NSMutableArray array];
    for (NSString *name in [self bundledFileNames]) {
        if (![[NSFileManager defaultManager]
                fileExistsAtPath:[dir stringByAppendingPathComponent:name]]) {
            [missing addObject:name];
        }
    }
    if (missing.count) {
        [self showAlert:@"Bundled files missing"
                message:[NSString stringWithFormat:
            @"This IPA was packaged without: %@\n\nExpected under gateway/ in the "
             "app bundle (CI copies them in). Rebuild the IPA; nothing was changed "
             "on the phone.", [missing componentsJoinedByString:@", "]]];
        return;
    }
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Install / Repair Gateway?"
        message:@"Asks the root helper daemon to install the bundled tweak "
                 ".deb, bridge and LaunchDaemon. If helper is not installed yet, "
                 "you get one-time .deb steps (Filza/Sileo, no laptop). "
                 "That installs the .deb with dpkg, restarts callservicesd + "
                 "mediaserverd, and (re)starts the bridge. Do not run during a "
                 "live call. Python 3 + ElleKit must already be installed from Sileo."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Install / Repair"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self runInstall];
        }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)runInstall {
    NSString *dir = [self bundledGatewayDir];
    [self performAction:@"Install / Repair Gateway" refreshAfter:YES work:^NSString *{
        NSString *reviveLog = SRReviveHelper(dir);
        NSDictionary *r = SRHelperRequest(@{
            @"cmd": @"install_repair",
            @"deb": [dir stringByAppendingPathComponent:@"com.simrelay.iphone7gateway.deb"],
            @"bridge": [dir stringByAppendingPathComponent:@"simrelay_bridge.py"],
            @"plist": [dir stringByAppendingPathComponent:@"com.simrelay.bridge.plist"],
            @"script": [dir stringByAppendingPathComponent:@"install-on-phone.sh"],
        }, 300);
        if (!r) return [reviveLog stringByAppendingString:SRHelperMissingText()];
        if ([r[@"output"] containsString:@"unknown cmd"]) {
            return [NSString stringWithFormat:@"%@\nOld helper does not know install_repair. Next step: install the new .deb once via Filza/Sileo (link in STATUS), then tap Install / Repair again. Nothing was changed.", reviveLog];
        }
        // Installer restarts helper 3s after finishing (never mid-dpkg);
        // wait for that restart so repair_all runs on the NEW helper.
        sleep(6);
        for (int i = 0; i < 15 && !SRHelperAlive(); i++) sleep(1);
        // Pairing secret is KEPT across installs so the paired XS keeps
        // working. Re-pair XS only if it reports pairing failed.
        NSDictionary *rep = SRHelperRequest(@{@"cmd": @"repair_all"}, 120);
        return [NSString stringWithFormat:@"%@\n%@\n== repair_all ==\n%@\n[app] helper ok=%@\n[app] Pairing secret kept across installs. Re-pair XS only if it shows pairing failed.%@", reviveLog,
                r[@"output"] ?: @"", rep[@"output"] ?: @"(repair_all no reply)", [r[@"ok"] boolValue] ? @"YES" : @"NO",
                [r[@"ok"] boolValue]
                    ? @"\n[app] Installer reported success via helper. STATUS + pairing are the proof."
                    : @"\n[app] Installer did NOT succeed. Nothing claimed installed."];
    }];
}

- (void)bridgeHelperAction:(NSString *)title cmd:(NSString *)cmd {
    NSString *dir = [self bundledGatewayDir];
    [self performAction:title refreshAfter:YES work:^NSString *{
        NSString *reviveLog = SRReviveHelper(dir);
        NSDictionary *r = SRHelperRequest(@{@"cmd": cmd}, 90);
        if (!r) return [reviveLog stringByAppendingString:SRHelperMissingText()];
        return [NSString stringWithFormat:@"%@\n[app] helper ok=%@",
                r[@"output"] ?: @"", [r[@"ok"] boolValue] ? @"YES" : @"NO"];
    }];
}
- (void)startTapped { [self bridgeHelperAction:@"Start Bridge" cmd:@"start_bridge"]; }
- (void)stopTapped { [self bridgeHelperAction:@"Stop Bridge" cmd:@"stop_bridge"]; }
- (void)restartTapped { [self bridgeHelperAction:@"Restart Bridge" cmd:@"restart_bridge"]; }
- (void)repairTapped {
    NSString *dir = [self bundledGatewayDir];
    [self performAction:@"Repair Helper + Sockets" refreshAfter:YES work:^NSString *{
        NSString *reviveLog = SRReviveHelper(dir);
        NSDictionary *r = SRHelperRequest(@{@"cmd": @"repair_all"}, 120);
        if (r && [r[@"output"] containsString:@"unknown cmd"]) {
            // Old helper: upgrade helper+tweak from bundled .deb first.
            NSDictionary *ins = SRHelperRequest(@{
                @"cmd": @"install_repair",
                @"deb": [dir stringByAppendingPathComponent:@"com.simrelay.iphone7gateway.deb"],
                @"bridge": [dir stringByAppendingPathComponent:@"simrelay_bridge.py"],
                @"plist": [dir stringByAppendingPathComponent:@"com.simrelay.bridge.plist"],
                @"script": [dir stringByAppendingPathComponent:@"install-on-phone.sh"],
            }, 300);
            for (int i = 0; i < 10 && !SRHelperAlive(); i++) sleep(1);
            NSDictionary *rep = SRHelperRequest(@{@"cmd": @"repair_all"}, 120);
            return [NSString stringWithFormat:@"%@\nOld helper found - upgraded from bundled .deb first.\n%@\n[pairing secret kept across installs]\n== repair_all (new helper) ==\n%@",
                    reviveLog, ins[@"output"] ?: @"(install no reply)",
                    rep[@"output"] ?: @"(repair no reply)"];
        }
        if (!r) return [reviveLog stringByAppendingString:SRHelperMissingText()];
        return [NSString stringWithFormat:@"%@\n%@\n[app] helper ok=%@", reviveLog,
                r[@"output"] ?: @"", [r[@"ok"] boolValue] ? @"YES" : @"NO"];
    }];
}
- (void)userspaceTapped {
    NSString *dir = [self bundledGatewayDir];
    [self performAction:@"Userspace Reboot" refreshAfter:NO work:^NSString *{
        NSString *reviveLog = SRReviveHelper(dir);
        NSDictionary *r = SRHelperRequest(@{@"cmd": @"userspace_reboot"}, 30);
        if (r) return [NSString stringWithFormat:@"%@\n%@\n[app] Userspace reboot starting - phone resprings, reopen app, tap Repair.", reviveLog, r[@"output"] ?: @""];
        NSString *sh = SRFindShell() ?: @"/bin/sh";
        NSMutableString *out = [NSMutableString stringWithString:reviveLog];
        for (NSNumber *persona in @[@YES, @NO]) {
            NSDictionary *s = SRSpawnCapture(sh, @[@"-c",
                @"export PATH=/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin; echo \"[uid=$(id -u)]\"; launchctl reboot userspace 2>&1; echo \"[reboot exit $?]\""],
                persona.boolValue, 15);
            [out appendFormat:@"-- launchctl reboot %@: %@\n", persona.boolValue ? @"persona" : @"plain", s[@"output"] ?: @""];
        }
        [out appendString:@"[app] If phone did not respring, exact leg above: app cannot userspace-reboot. Open Dopamine -> settings/userspace reboot or re-jailbreak, then reopen app and tap Repair.\n"];
        return out;
    }];
}

- (void)respringTapped {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Respring SpringBoard?"
        message:@"Reloads SpringBoard so the tel: dialing hook on port 18767 loads. Do not run during a live call."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Respring" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [self bridgeHelperAction:@"Respring SpringBoard" cmd:@"restart_springboard"];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)doctorTapped {
    [self performAction:@"Run Doctor (Find Culprit)" refreshAfter:YES work:^NSString *{
        NSMutableString *out = [NSMutableString string];
        NSDictionary *ctrlR = SRSocketExchange(kCtrlSock, @"{\"cmd\":\"diag\"}", 3.0,
            ^BOOL(NSDictionary *json, NSString *line) { return [json[@"event"] isEqualToString:@"diag"]; });
        NSDictionary *sbR = SRSocketExchange(kSpringBoardSock, @"ping", 2.0,
            ^BOOL(NSDictionary *json, NSString *line) { return YES; });
        NSDictionary *audLineR = SRSocketExchange(kAudioDiagSock, @"\n", 2.0,
            ^BOOL(NSDictionary *json, NSString *line) { return YES; });
        NSDictionary *h = SRHelperRequest(@{@"cmd": @"doctor"}, 30);
        if (h[@"output"]) {
            [out appendString:h[@"output"]];
        } else {
            [out appendString:@"=== DIRECT SOCKET DOCTOR (helper unreachable) ===\n"];
            [out appendFormat:@"ctrl 18765: %@ %@\n", [ctrlR[@"connected"] boolValue] ? @"OK" : @"MISSING", [ctrlR[@"lines"] componentsJoinedByString:@" | "]];
            [out appendFormat:@"tel  18767: %@ %@\n", [sbR[@"connected"] boolValue] ? @"OK" : @"MISSING", [sbR[@"lines"] componentsJoinedByString:@" | "]];
            [out appendFormat:@"audio 18769: %@ %@\n", [audLineR[@"connected"] boolValue] ? @"OK" : @"MISSING", [audLineR[@"lines"] componentsJoinedByString:@" | "]];
        }
        NSString *summary = [out copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.lastDoctorOutput = summary;
            NSRange cr = [summary rangeOfString:@"--- CULPRITS FOUND"];
            NSRange nr = [summary rangeOfString:@"--- NO OBVIOUS CULPRIT"];
            if (cr.location != NSNotFound) {
                self.verdictLabel.text = [summary substringFromIndex:cr.location];
                self.verdictLabel.textColor = kBad();
            } else if (nr.location != NSNotFound) {
                self.verdictLabel.text = [summary substringFromIndex:nr.location];
                self.verdictLabel.textColor = kGood();
            } else {
                self.verdictLabel.text = summary.length > 600 ? [summary substringToIndex:600] : summary;
                self.verdictLabel.textColor = kWarn();
            }
        });
        return summary;
    }];
}
- (void)refreshTapped { [self refreshStatus]; }

- (void)pingTapped {
    [self performAction:@"Socket Ping" refreshAfter:NO work:^NSString *{
        NSMutableString *out = [NSMutableString stringWithString:
            @"Note: this briefly displaces the bridge's control connection; "
             "the bridge reconnects on its own.\n"];
        __block BOOL gotPong = NO;
        NSDictionary *r = SRSocketExchangeRetry(kCtrlSock, @"{\"cmd\":\"ping\"}", 3.0,
            ^BOOL(NSDictionary *json, NSString *line) {
                if ([json[@"event"] isEqualToString:@"pong"]) { gotPong = YES; return YES; }
                return NO;
            });
        if (![r[@"connected"] boolValue]) {
            [out appendFormat:@"FAIL leg 1 (no socket): %@\n"
             "The tweak control hook is not listening - tweak not loaded in "
             "callservicesd, or the phone is not jailbroken. Check STATUS rows.",
             r[@"error"]];
            return out;
        }
        [out appendString:@"Connected. Lines received:\n"];
        for (NSString *line in r[@"lines"]) [out appendFormat:@"  %@\n", line];
        if (gotPong) {
            [out appendString:@"OK: pong received - control hook alive (detail line "
                              @"above names TUCallCenter/TUDialRequest/TUHandle/dial selector)."];
        } else {
            [out appendString:@"FAIL leg 2 (no pong): connected but no pong in 3s. "
                              @"A call_status line alone only proves the accept loop; "
                              @"the ping handler (main queue in callservicesd) did not answer."];
        }
        return out;
    }];
}

- (void)dialTapped {
    NSString *number = [self.numberField.text
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"+0123456789*#"];
    BOOL valid = number.length >= 3 &&
        [number rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound;
    if (!valid) {
        [self showAlert:@"Enter a number"
                message:@"Dial Test needs a number like +923001234567 (digits, +, *, # only). "
                         "This places a real cellular call from the iPhone 7 SIM."];
        return;
    }
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Dial test?"
        message:[NSString stringWithFormat:
            @"Places a real call to %@ from the iPhone 7 SIM via the tweak socket, "
             "and listens ~6s for dial_ack / call_status. This briefly displaces "
             "the bridge's control connection (it reconnects).", number]
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Dial"
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            [self runDialTest:number];
        }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)bypassOnTapped {
    [self performAction:@"Normal Calls (kill switch)" refreshAfter:NO work:^NSString *{
        NSDictionary *r = SRHelperRequest(@{@"cmd": @"bypass_on"}, 10);
        return r[@"output"] ?: @"Normal calls ON - relay voice bypassed.";
    }];
}
- (void)bypassOffTapped {
    [self performAction:@"Relay Audio ON" refreshAfter:NO work:^NSString *{
        NSDictionary *r = SRHelperRequest(@{@"cmd": @"bypass_off"}, 10);
        return r[@"output"] ?: @"Relay audio ON.";
    }];
}
- (void)diagCmd:(NSString *)cmd title:(NSString *)title {
    [self performAction:title refreshAfter:NO work:^NSString *{
        NSDictionary *r = SRHelperRequest(@{@"cmd": cmd}, 10);
        return r[@"output"] ?: title;
    }];
}
- (void)diagOnTapped { [self diagCmd:@"diag_on" title:@"Diag ON"]; }
- (void)diagOffTapped { [self diagCmd:@"diag_off" title:@"Diag OFF"]; }
- (void)diagToneTapped { [self diagCmd:@"diag_tone_on" title:@"Diag Tone ON"]; }
- (void)diagToneOffTapped { [self diagCmd:@"diag_tone_off" title:@"Diag Tone OFF"]; }
- (void)testToneTapped {
    [self performAction:@"Send Tone to XS" refreshAfter:NO work:^NSString *{
        NSDictionary *r = SRHelperRequest(@{@"cmd": @"test_tone"}, 10);
        return r[@"output"] ?: @"Tone requested - listen on XS.";
    }];
}
- (void)runDialTest:(NSString *)number {
    [self performAction:@"Dial Test" refreshAfter:NO work:^NSString *{
        NSMutableString *out = [NSMutableString stringWithFormat:
            @"Dialing %@ via %@ (listening up to ~6s)…\n", number, kCtrlSock];
        NSData *reqData = [NSJSONSerialization dataWithJSONObject:
            @{@"cmd": @"dial", @"number": number} options:0 error:nil];
        NSString *req = [[NSString alloc] initWithData:reqData encoding:NSUTF8StringEncoding];
        __block NSDictionary *ack = nil;
        __block NSDictionary *lastStatus = nil;
        NSDictionary *r = SRSocketExchangeRetry(kCtrlSock, req, 6.0,
            ^BOOL(NSDictionary *json, NSString *line) {
                NSString *event = json[@"event"];
                if ([event isEqualToString:@"dial_ack"]) {
                    ack = json;
                    if (![json[@"ok"] boolValue]) return YES; // failing leg named below
                } else if ([event isEqualToString:@"call_status"]) {
                    lastStatus = json;
                    int s = [json[@"status"] intValue];
                    if (s == 1 || s == 6 || s == 7) return YES; // active/ended/missed
                }
                return NO;
            });
        if (![r[@"connected"] boolValue]) {
            [out appendFormat:@"FAIL leg 1 (no socket): %@\n"
             "Tweak control hook is not listening - tweak not loaded in "
             "callservicesd, or not jailbroken. No call was placed by this test.",
             r[@"error"]];
            return out;
        }
        [out appendString:@"Lines received:\n"];
        for (NSString *line in r[@"lines"]) [out appendFormat:@"  %@\n", line];
        if (!ack) {
            [out appendString:@"FAIL leg 2 (no ack): connected, dial sent, but no "
                              @"dial_ack within ~6s. The hook's command handler did "
                              @"not answer; whether a call started is unknown - "
                              @"check the iPhone 7 screen / bridge log."];
        } else if (![ack[@"ok"] boolValue]) {
            [out appendFormat:@"FAIL leg 3 (dial_ack ok=false): detail=%@\n"
             "Note: on failure the hook also tries a tel: URL fallback, so watch "
             "the iPhone 7 screen before assuming no call started.",
             ack[@"detail"] ?: @"(no detail)"];
        } else if (!lastStatus) {
            [out appendFormat:@"PARTIAL: dial_ack ok=true (detail=%@) but no "
             @"call_status within ~6s. Dial was accepted; call progress is "
             @"unproven - check the phone / bridge log.", ack[@"detail"] ?: @""];
        } else {
            static NSDictionary *names = nil;
            static dispatch_once_t once;
            dispatch_once(&once, ^{
                names = @{@0: @"none/idle", @1: @"active", @2: @"holding",
                          @3: @"dialing", @4: @"ringing (incoming)",
                          @6: @"ended", @7: @"missed"};
            });
            NSNumber *s = lastStatus[@"status"];
            [out appendFormat:@"OK: dial_ack ok=true, call_status %@ (%@) number=%@ uuid=%@. "
             @"Audio is NOT proven by this test - that needs a paired handset call.",
             s, names[s] ?: @"unknown", lastStatus[@"number"] ?: @"",
             lastStatus[@"uuid"] ?: @""];
        }
        return out;
    }];
}

- (void)copyPayloadTapped {
    if (!self.pairingPayload.length) {
        [self showAlert:@"No pairing payload yet"
                message:@"Install / Repair and Start Bridge first, then Refresh. "
                         "The payload comes from gateway.json."];
        return;
    }
    [UIPasteboard generalPasteboard].string = self.pairingPayload;
    [self showAlert:@"Copied"
            message:@"Pairing payload copied (it contains the pairing secret - "
                     "paste it only into your own SIM Relay client)."];
}

- (void)copyDiagnosticsTapped {
    NSMutableString *diag = [NSMutableString stringWithFormat:
        @"SIM Relay iPhone 7 Gateway app v%@ diagnostics\n"
         "Generated: %@\nApp uid: %d  Bundle: %@\n\nSTATUS\n",
        kAppVersion, [NSDate date], (int)getuid(), [NSBundle mainBundle].bundlePath];
    NSMutableArray *bad = [NSMutableArray array];
    for (NSDictionary *e in self.statusEntries ?: @[]) {
        if ([e[@"state"] integerValue] == SRStateBad) [bad addObject:e[@"title"] ?: @"?"];
    }
    if (bad.count == 0) {
        [diag appendString:@"What this means: Gateway looks ready. Next step: on XS, Paste & connect, then dial.\n\n"];
    } else {
        [diag appendFormat:@"What this means: Not ready yet - %@ needs fixing. Next step: tap Install / Repair Gateway, then Repair Helper + Sockets, then copy diagnostics again.\n\n",
         [bad componentsJoinedByString:@", "]];
    }
    for (NSDictionary *e in self.statusEntries ?: @[]) {
        [diag appendFormat:@"- %@: %@\n", e[@"title"], e[@"value"]];
    }
    [diag appendFormat:@"\nPAIRING (secret redacted)\nCode: %@\nHost: %@\nRelay: %@\n"
     "Payload: simrelay://pair?code=%@&host=%@&relay=<redacted-in-diagnostics>&s=<redacted>\n",
     self.pairingCode ?: @"—", self.pairingHost ?: @"—", self.pairingRelay ?: @"—",
     self.pairingCode ?: @"", self.pairingHost ?: @""];
    [diag appendFormat:@"\nDOCTOR\n%@\n", self.lastDoctorOutput ?: @"(not run yet - tap Run Doctor)"];
    [diag appendFormat:@"\nLAST ACTION: %@\n%@\n\nBRIDGE LOG TAIL\n%@\n",
     self.lastActionTitle ?: @"", self.lastActionOutput ?: @"",
     self.bridgeLogTail ?: @""];
    [diag appendFormat:@"\nHOOK LOG\n%@\n%@\nPOSTINST LOG\n%@\n",
     [self readTail:@"/var/jb/tmp/simrelay_hook.log" maxBytes:8192] ?: @"(none /var/jb/tmp)",
     [self readTail:@"/tmp/simrelay_hook.log" maxBytes:8192] ?: @"(none /tmp)",
     [self readTail:@"/var/jb/tmp/simrelay_postinst.log" maxBytes:8192] ?: @"(none)"];
    [diag appendFormat:@"\nBREADCRUMB LOG\n%@\n", SRReadBreadcrumbs()];
    [UIPasteboard generalPasteboard].string = diag;
    [self showAlert:@"Copied"
            message:@"Diagnostics copied to the clipboard (pairing secret redacted)."];
}

// ---------------------------------------------------------------------------
// Status refresh
// ---------------------------------------------------------------------------

- (NSDictionary *)entry:(NSString *)key title:(NSString *)title
                  value:(NSString *)value state:(SRState)state {
    return @{@"key": key ?: @"?", @"title": title ?: @"?", @"value": value ?: @"", @"state": @(state)};
}

- (NSString *)readTail:(NSString *)path maxBytes:(NSUInteger)maxBytes {
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return nil;
    @try {
        unsigned long long size = [fh seekToEndOfFile];
        unsigned long long start = size > maxBytes ? size - maxBytes : 0;
        [fh seekToFileOffset:start];
        NSData *data = [fh readDataToEndOfFile];
        [fh closeFile];
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
            ?: [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
        if (start > 0 && text.length) {
            NSRange nl = [text rangeOfString:@"\n"];
            if (nl.location != NSNotFound) text = [text substringFromIndex:nl.location + 1];
            text = [@"…(truncated)…\n" stringByAppendingString:text];
        }
        return text;
    } @catch (NSException *e) {
        return nil;
    }
}

- (void)refreshStatus {
    if (self.busy) return;
    [self setBusy:YES text:@"Refreshing status …"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
        NSMutableDictionary *dash = [NSMutableDictionary dictionary];
        NSString *tail = nil, *code = nil, *secret = nil, *relay = nil, *host = nil;
       @try {
        // READ-ONLY refresh (v0.3.1): no spawn/persona/sudo/helper-revive
        // here or on launch - that auto-revive crashed v0.3.0 on open.
        // Revive runs only on explicit Repair/Install/Start taps.
        SRBreadcrumb(@"refresh leg: start");
        NSDictionary *helper = nil;
        @try { helper = SRHelperRequest(@{@"cmd": @"status"}, 15); }
        @catch (NSException *e) { SRBreadcrumb([NSString stringWithFormat:@"refresh helper exception %@: %@", e.name, e.reason]); }
        NSString *helperOut = [helper[@"output"] isKindOfClass:[NSString class]]
            ? helper[@"output"] : nil;
        if (helperOut.length > 24000) helperOut = [helperOut substringToIndex:24000];

        SRBreadcrumb(@"refresh leg: jailbreak/python stat");
        // Jailbreak
        BOOL isDir = NO;
        BOOL jb = SRPathExists(kJB, &isDir, NULL) && isDir;
        [entries addObject:[self entry:@"jailbreak" title:@"Jailbreak (/var/jb)"
            value:jb ? @"/var/jb present (rootless). Re-jailbreak with Dopamine after every reboot."
                     : @"/var/jb MISSING - jailbreak with Dopamine (rootless) first."
            state:jb ? SRStateOK : SRStateBad]];

        // Python
        NSString *py = @"/var/jb/usr/bin/python3";
        if (access(py.fileSystemRepresentation, X_OK) == 0) {
            // No spawn on refresh (crash-proof launch); existence only.
            [entries addObject:[self entry:@"python" title:@"Python 3"
                value:[NSString stringWithFormat:@"%@ present (executable)", py]
                state:SRStateOK]];
        } else {
            [entries addObject:[self entry:@"python" title:@"Python 3"
                value:[NSString stringWithFormat:@"%@ MISSING - install 'Python 3' in Sileo.", py]
                state:SRStateBad]];
        }

        SRBreadcrumb(@"refresh leg: dpkg status read");
        // Tweak package: dpkg status file first, root dpkg-query fallback.
        NSString *tweakValue = nil;
        SRState tweakState = SRStateBad;
        NSString *statusText = nil;
        @try { statusText = [NSString stringWithContentsOfFile:
            @"/var/jb/var/lib/dpkg/status" encoding:NSUTF8StringEncoding error:nil]; }
        @catch (NSException *e) { SRBreadcrumb([NSString stringWithFormat:@"refresh dpkg exception %@", e.reason]); }
        if (statusText.length) {
            for (NSString *stanza in [statusText componentsSeparatedByString:@"\n\n"]) {
                if (![stanza containsString:
                        [NSString stringWithFormat:@"Package: %@\n", kTweakPackage]] &&
                    ![stanza hasPrefix:[NSString stringWithFormat:@"Package: %@", kTweakPackage]]) {
                    continue;
                }
                NSString *version = @"?", *status = @"?";
                for (NSString *line in [stanza componentsSeparatedByString:@"\n"]) {
                    if ([line hasPrefix:@"Version: "]) version = [line substringFromIndex:9];
                    if ([line hasPrefix:@"Status: "]) status = [line substringFromIndex:8];
                }
                BOOL installed = [status containsString:@"installed"] &&
                                 ![status containsString:@"not-installed"] &&
                                 ![status containsString:@"deinstall"];
                tweakValue = [status containsString:@"half-configured"]
                    ? [NSString stringWithFormat:@"%@ %@ HALF-INSTALLED (postinst did not finish). Tap Install / Repair - it finishes the install and shows the postinst error in Logs.", kTweakPackage, version]
                    : [NSString stringWithFormat:@"%@ %@ - dpkg status: %@",
                              kTweakPackage, version, status];
                tweakState = installed ? SRStateOK : SRStateWarn;
                break;
            }
            if (!tweakValue) {
                tweakValue = [NSString stringWithFormat:
                    @"%@ not in /var/jb/var/lib/dpkg/status - not installed. "
                     "Run Install / Repair.", kTweakPackage];
            }
        } else if (helperOut) {
            tweakValue = [NSString stringWithFormat:
                @"dpkg status file unreadable; helper said:\n%@", helperOut];
            tweakState = [helperOut containsString:@"install ok installed"]
                ? SRStateOK : SRStateWarn;
        } else {
            tweakValue = @"dpkg status unreadable and helper not reachable - "
                          "install the .deb once via Filza/Sileo (helper row).";
            tweakState = SRStateWarn;
        }
        [entries addObject:[self entry:@"tweak" title:@"Tweak package (dpkg)"
                                 value:tweakValue state:tweakState]];

        SRBreadcrumb(@"refresh leg: non-destructive socket probes");
        // NEVER probe audio port 18766 (that kicks the live bridge off)!
        // Use 18765 (multi-client ctrl), 18767 (SpringBoard ping), and
        // 18769 (read-only mediaserverd audio-diag JSON).
        NSDictionary *ctrlProbe = SRSocketExchange(kCtrlSock, @"{\"cmd\":\"diag\"}", 1.5,
            ^BOOL(NSDictionary *json, NSString *line) { return [json[@"event"] isEqualToString:@"diag"]; });
        BOOL ctrlUp = [ctrlProbe[@"connected"] boolValue];
        NSString *ctrlDetail = ctrlUp ? @"Ready - callservicesd hook on 127.0.0.1:18765"
                                      : @"MISSING - 127.0.0.1:18765 not listening (tap Repair Sockets or Userspace Reboot)";
        if (ctrlUp) {
            for (NSString *ln in ctrlProbe[@"lines"]) {
                NSDictionary *j = SRJSONOfLine(ln);
                if ([j[@"event"] isEqualToString:@"diag"]) {
                    ctrlDetail = [NSString stringWithFormat:@"OK pid=%@ clients=%@ status=%@ lastDial=%@/%@ms sb18767=%@",
                        j[@"pid"], j[@"ctrlClients"], j[@"callStatus"], j[@"lastDialPath"], j[@"lastDialMs"], j[@"sb18767Ok"]];
                    if (j[@"callStatus"]) dash[@"callStatus"] = j[@"callStatus"];
                    break;
                }
            }
        }
        dash[@"ctrlUp"] = @(ctrlUp);
        // Phones only: bridge publishes deduped authed device sessions
        // (stale >45s pruned). Internal ctrl sockets (bridge + this
        // probe) previously showed as "2 clients" with no phone pair.
        @try {
            NSData *cd = [NSData dataWithContentsOfFile:@"/var/jb/tmp/simrelay_clients.json"];
            id cj = cd ? [NSJSONSerialization JSONObjectWithData:cd options:0 error:nil] : nil;
            if ([cj isKindOfClass:[NSDictionary class]] &&
                [cj[@"count"] isKindOfClass:[NSNumber class]]) {
                double upd = [cj[@"updatedAt"] doubleValue];
                double age = upd > 0 ? [[NSDate date] timeIntervalSince1970] - upd : 9999;
                if (age < 120) {
                    dash[@"phoneClients"] = cj[@"count"];
                    NSMutableArray *names = [NSMutableArray array];
                    for (id c in cj[@"clients"]) {
                        if ([c isKindOfClass:[NSDictionary class]] &&
                            [c[@"name"] isKindOfClass:[NSString class]])
                            [names addObject:c[@"name"]];
                    }
                    if (names.count) dash[@"phoneClientNames"] =
                        [names componentsJoinedByString:@", "];
                }
            }
        } @catch (NSException *e) { }
        [entries addObject:[self entry:@"ctrl" title:@"Control link (callservicesd 18765)"
                                 value:ctrlDetail state:ctrlUp ? SRStateOK : SRStateBad]];

        NSDictionary *sbProbe = SRSocketExchange(kSpringBoardSock, @"ping", 1.5,
            ^BOOL(NSDictionary *json, NSString *line) { return YES; });
        BOOL sbUp = [sbProbe[@"connected"] boolValue];
        NSString *sbDetail = sbUp ? @"OK - SpringBoard hook on 127.0.0.1:18767"
                                  : @"MISSING - tap Respring (load 18767) or Userspace Reboot (needed for tel: dialing!)";
        if (sbUp && [sbProbe[@"lines"] count]) {
            NSDictionary *j = SRJSONOfLine(sbProbe[@"lines"][0]);
            if (j) sbDetail = [NSString stringWithFormat:@"OK pid=%@ lastTelMs=%@ (%@)",
                               j[@"pid"], j[@"lastTelMs"], j[@"lastTelResult"]];
        }
        dash[@"sbUp"] = @(sbUp);
        if (sbUp) {
            NSDictionary *devProbe = SRSocketExchange(kSpringBoardSock, @"status", 1.5,
                ^BOOL(NSDictionary *json, NSString *line) { return YES; });
            if ([devProbe[@"lines"] count]) {
                NSDictionary *dj = SRJSONOfLine(devProbe[@"lines"][0]);
                if (dj[@"signalLevel"]) dash[@"signalLevel"] = dj[@"signalLevel"];
                if (dj[@"carrier"]) dash[@"carrier"] = dj[@"carrier"];
            }
        }
        [entries addObject:[self entry:@"sb" title:@"Dial link (SpringBoard 18767)"
                                 value:sbDetail state:sbUp ? SRStateOK : SRStateBad]];

        NSDictionary *audProbe = SRSocketExchange(kAudioDiagSock, @"\n", 1.5,
            ^BOOL(NSDictionary *json, NSString *line) { return YES; });
        BOOL audUp = [audProbe[@"connected"] boolValue];
        SRState audState = audUp ? SRStateOK : SRStateBad;
        NSString *audDetail = audUp ? @"OK - mediaserverd diag on 127.0.0.1:18769"
                                    : @"MISSING - 127.0.0.1:18769 not listening (install 0.7.17 deb + Userspace Reboot)";
        if (audUp && [audProbe[@"lines"] count]) {
            NSDictionary *j = SRJSONOfLine(audProbe[@"lines"][0]);
            if (j) {
                BOOL bypass = [j[@"bypassFile"] boolValue];
                BOOL bridgeConn = [j[@"bridgeConnected"] boolValue];
                BOOL relayOn = [j[@"relayActive"] boolValue];
                int hookMask = [j[@"hookMask"] intValue];
                int bErr = [j[@"statBypassErrno"] intValue];
                int fErr = [j[@"statFlagErrno"] intValue];
                audDetail = [NSString stringWithFormat:@"pid=%@ hooks=0x%x gate=%@ bypass=%@ flag=%@(age=%@s) statErr=(%d,%d) bridge=%@ drops=%@ feeders=%@ down=%@(pk=%@) up=%@(pk=%@) sel=%@:%@",
                    j[@"pid"], hookMask, relayOn ? @"ACTIVE" : @"BYPASS", bypass ? @"ON" : @"off",
                    [j[@"flagFile"] boolValue] ? @"yes" : @"no", j[@"flagAgeSec"], bErr, fErr,
                    bridgeConn ? @"OK" : @"DOWN", j[@"bridgeDisconnects"], j[@"feederCount"],
                    j[@"downFrames"], j[@"downPeak"], j[@"upFrames"], j[@"upPeak"],
                    j[@"selectedSubtype"], j[@"selectedBus"]];
                dash[@"relayActive"] = @(relayOn);
                dash[@"bypass"] = @(bypass);
                dash[@"bridgeConn"] = @(bridgeConn);
                if (j[@"downPeak"]) dash[@"downPeak"] = j[@"downPeak"];
                if (j[@"upPeak"]) dash[@"upPeak"] = j[@"upPeak"];
                if (j[@"feederCount"]) dash[@"feederCount"] = j[@"feederCount"];
                if (bypass || !bridgeConn || hookMask == 0 || (bErr && bErr != 2) || (fErr && fErr != 2))
                    audState = SRStateBad;
                else if (!relayOn)
                    audState = SRStateWarn;
            }
        }
        dash[@"audUp"] = @(audUp);
        [entries addObject:[self entry:@"audio" title:@"Audio diag (mediaserverd 18769)"
                                 value:audDetail state:audState]];

        // Helper + bridge via helper daemon (persona route proven denied).
        dash[@"helperUp"] = @(helper != nil);
        [entries addObject:[self entry:@"helper" title:@"Root helper daemon"
            value:helper ? [NSString stringWithFormat:@"alive via %@\n%@",
                            kHelperSock,
                            [helperOut componentsSeparatedByString:@"\n"].firstObject ?: @""]
                         : SRHelperMissingText()
            state:helper ? SRStateOK : SRStateBad]];
        NSString *bridgeSection = SRHelperSection(helperOut, @"== bridge launchctl");
        NSString *hookSection = SRHelperSection(helperOut, @"== hook log");
        BOOL daemonRunning = [bridgeSection containsString:@"state = running"] ||
                             [bridgeSection containsString:@"pid = "];
        BOOL daemonLoaded = bridgeSection.length > 0 &&
                            ![bridgeSection containsString:@"Could not find service"];
        NSString *bridgeValue = @"helper not reachable - bridge state unknown. "
                                 "Install the .deb once (see helper row).";
        if (helperOut) {
            bridgeValue = bridgeSection.length ? bridgeSection
                : @"helper replied but launchctl print gave no bridge line - tap Restart Bridge, then Refresh.";
            // Hook injection proof rides along in helper status.
            if (hookSection.length) {
                bridgeValue = [bridgeValue stringByAppendingFormat:@"\n\n== hook log ==\n%@", hookSection];
            }
        }
        dash[@"bridgeUp"] = @(daemonRunning);
        [entries addObject:[self entry:@"bridge" title:@"Bridge daemon (launchctl)"
            value:bridgeValue
            state:daemonRunning ? SRStateOK : (daemonLoaded ? SRStateWarn : SRStateBad)]];

        SRBreadcrumb(@"refresh leg: log tail");
        // Log freshness + tail (direct read, root tail fallback).
        BOOL logExists = SRPathExists(kBridgeLog, NULL, NULL);
        [entries addObject:[self entry:@"logfresh" title:@"Bridge log freshness"
            value:logExists ? [NSString stringWithFormat:@"%@\nmodified %@\nstdout log %@",
                               kBridgeLog, SRAgeString(kBridgeLog), SRAgeString(kBridgeOutLog)]
                            : [NSString stringWithFormat:@"%@ missing - bridge has not run yet "
                               @"(or cannot write /var/jb/tmp).", kBridgeLog]
            state:logExists ? SRStateOK : SRStateWarn]];
        @try { tail = [self readTail:kBridgeLog maxBytes:32768]; }
        @catch (NSException *e) { SRBreadcrumb([NSString stringWithFormat:@"refresh tail exception %@", e.reason]); }
        if (!tail.length && helperOut) tail = helperOut;
        if (tail.length > 4000) {
            tail = [@"…(truncated)…\n" stringByAppendingString:
                    [tail substringFromIndex:tail.length - 4000]];
        }

        // Config + pairing via helper (gateway.json is root mode 600;
        // direct app read fails - that was the Code: - screenshot).
        NSDictionary *config = nil;
        NSString *configNote = nil;
        if ([helper[@"config"] isKindOfClass:[NSDictionary class]]) {
            config = helper[@"config"];
            configNote = @"read by root helper";
        }
        if (!config) {
            NSData *cfgData = [NSData dataWithContentsOfFile:kConfigPath];
            if (cfgData) {
                id parsed = [NSJSONSerialization JSONObjectWithData:cfgData options:0 error:nil];
                if ([parsed isKindOfClass:[NSDictionary class]]) config = parsed;
            }
        }
        if (!config) {
            configNote = helper
                ? @"helper reachable but gateway.json missing - Start Bridge, then Refresh"
                : @"helper not reachable and direct read denied (root mode 600)";
        }
        if (host) dash[@"host"] = host;
        code = [config[@"code"] isKindOfClass:[NSString class]] ? config[@"code"] : nil;
        secret = [config[@"secret"] isKindOfClass:[NSString class]] ? config[@"secret"] : nil;
        relay = [config[@"relay"] isKindOfClass:[NSString class]] ? config[@"relay"] : nil;
        SRBreadcrumb(@"refresh leg: config/local IP");
        @try { host = SRLocalIP(); } @catch (NSException *e) { SRBreadcrumb(@"refresh IP exception"); }
        if (config && code.length) {
            [entries addObject:[self entry:@"config" title:@"Config (gateway.json)"
                value:[NSString stringWithFormat:@"%@\ncode=%@ relay=%@ secret=%@%@",
                       kConfigPath, code, relay ?: @"(none)",
                       secret.length ? @"present (hidden here)" : @"MISSING",
                       configNote ? [NSString stringWithFormat:@"\n(%@)", configNote] : @""]
                state:secret.length ? SRStateOK : SRStateWarn]];
        } else {
            [entries addObject:[self entry:@"config" title:@"Config (gateway.json)"
                value:[NSString stringWithFormat:
                    @"%@ not readable / no code yet. The bridge creates it on first "
                     "start - Install / Repair, then Start Bridge, then Refresh.%@",
                    kConfigPath,
                    configNote ? [NSString stringWithFormat:@"\n%@", configNote] : @""]
                state:SRStateWarn]];
        }

        SRBreadcrumb(@"refresh leg: bundled stat");
        // Bundled files
        NSMutableString *bundled = [NSMutableString string];
        BOOL allBundled = YES;
        for (NSString *name in [self bundledFileNames]) {
            NSString *p = [[self bundledGatewayDir] stringByAppendingPathComponent:name];
            struct stat st;
            if (stat(p.fileSystemRepresentation, &st) == 0) {
                [bundled appendFormat:@"gateway/%@ (%lld bytes)\n", name, (long long)st.st_size];
            } else {
                allBundled = NO;
                [bundled appendFormat:@"gateway/%@ MISSING from IPA\n", name];
            }
        }
        [entries addObject:[self entry:@"bundled" title:@"Bundled gateway files"
            value:[bundled stringByTrimmingCharactersInSet:
                   [NSCharacterSet whitespaceAndNewlineCharacterSet]]
            state:allBundled ? SRStateOK : SRStateBad]];

        [entries addObject:[self entry:@"app" title:@"This app"
            value:[NSString stringWithFormat:
                @"v%@ uid=%d gid=%d bundle=%@\nLaunch/Refresh are read-only (no spawn/revive); "
                 "repair runs only on explicit tap. Breadcrumb log: %@",
                kAppVersion, (int)getuid(), (int)getgid(), [NSBundle mainBundle].bundlePath,
                SRBreadcrumbPath()]
            state:SRStateNeutral]];

       } @catch (NSException *e) {
        SRBreadcrumb([NSString stringWithFormat:@"refresh leg exception %@: %@ stack=%@", e.name, e.reason, e.callStackSymbols]);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setBusy:NO text:@"Status check hit a problem - see Logs. Tap Repair Helper + Sockets."];
            [self updateLogView];
        });
        return;
       }
        SRBreadcrumb(@"refresh leg: main-thread apply");
        dispatch_async(dispatch_get_main_queue(), ^{
          @try {
            self.statusEntries = entries;
            for (NSDictionary *e in entries) {
                UILabel *label = self.rowValues[e[@"key"]];
                if (!label) continue;
                label.text = e[@"value"];
                switch ((SRState)[e[@"state"] integerValue]) {
                    case SRStateOK: label.textColor = kText(); break;
                    case SRStateWarn: label.textColor = kWarn(); break;
                    case SRStateBad: label.textColor = kBad(); break;
                    default: label.textColor = kMuted(); break;
                }
            }
            if (host) dash[@"host"] = host;
            [self applyDashboard:dash];
            self.bridgeLogTail = tail.length ? tail : @"(bridge log empty or unreadable)";
            [self updatePairingWithCode:code secret:secret relay:relay host:host];
            [self updateLogView];
            SRBreadcrumb(@"refresh done");
            [self setBusy:NO text:@"Ready. If anything is red, tap Repair Helper + Sockets."];
          } @catch (NSException *e) {
            SRBreadcrumb([NSString stringWithFormat:@"refresh apply exception %@: %@", e.name, e.reason]);
            [self setBusy:NO text:@"Status check hit a problem - see Logs. Tap Repair Helper + Sockets."];
          }
        });
    });
}

- (void)updatePairingWithCode:(NSString *)code secret:(NSString *)secret
                        relay:(NSString *)relay host:(NSString *)host {
    self.pairingCode = code;
    self.pairingHost = host;
    self.pairingRelay = relay;
    self.pairCodeLabel.text = [NSString stringWithFormat:@"Code: %@", code ?: @"—"];
    self.pairHostLabel.text = [NSString stringWithFormat:@"Host (en0): %@",
                               host ?: @"no Wi-Fi IP found"];
    self.pairRelayLabel.text = [NSString stringWithFormat:@"Relay: %@", relay ?: @"—"];
    if (code.length && secret.length) {
        NSMutableCharacterSet *allowed = [NSMutableCharacterSet alphanumericCharacterSet];
        [allowed addCharactersInString:@"-._~"];
        NSString *relayEnc = [(relay ?: @"")
            stringByAddingPercentEncodingWithAllowedCharacters:allowed];
        self.pairingPayload = [NSString stringWithFormat:
            @"simrelay://pair?code=%@&host=%@&relay=%@&s=%@",
            code, host ?: @"", relayEnc ?: @"", secret];
        self.payloadView.text = self.pairingPayload;
        self.qrView.image = SRQRImage(self.pairingPayload);
        self.qrPlaceholder.hidden = self.qrView.image != nil;
        self.qrPlaceholder.text = @"Pairing ready. Scan this QR with SIM Relay on your other iPhone, or tap Copy Pairing Payload and paste it there - it connects by itself.";
    } else {
        self.pairingPayload = nil;
        self.qrView.image = nil;
        self.qrPlaceholder.hidden = NO;
        self.qrPlaceholder.text = @"No pairing yet. Tap Install / Repair, then Start Bridge - your QR and code appear here.";
        self.payloadView.text = @"QR payload will appear here once gateway.json exists "
                                @"(Install / Repair, then Start Bridge, then Refresh).";
    }
}

@end

// ---------------------------------------------------------------------------
// App entry
// ---------------------------------------------------------------------------

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation AppDelegate
- (BOOL)application:(UIApplication *)application
    didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.backgroundColor = kBG();
    self.window.rootViewController = [[GatewayViewController alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char *argv[]) {
    signal(SIGPIPE, SIG_IGN); // dead helper socket must never kill app
    NSSetUncaughtExceptionHandler(&SRUncaught);
    SRBreadcrumb(@"main start v0.5.27");
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
